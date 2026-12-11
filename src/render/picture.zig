//! A page's pictures (ISO 32000-1, 8.9): image XObjects and inline images, their
//! samples as grays (any depth, any colour space, through `/Decode`, which a JPEG's
//! samples go through as a PDF stores them, by noface's own decoder), a stencil mask as
//! the fill colour where it's set. Each is drawn through the transform that maps its
//! unit square onto the page, each pixel the mean of the samples its footprint covers
//! (the one under its centre, drawn larger than its samples), inside the clip, and an
//! image's own mask (a soft mask or an image mask, 8.9.6) read there alike as the share
//! of it that covers what's below, its mask made as a picture is, in the same limits. So
//! a picture or a stencil drawn smaller than its samples keeps its thin strokes, a share
//! of each pixel, where a sample at each centre passed them over. One of
//! more samples than a page's grays hold is sampled down as it's unpacked; one damaged,
//! past what a picture may unpack to or past the page's budget is passed over, the rest
//! of the page drawn. Memory running out isn't the picture's: `draw` lets it go up, as
//! it does from every part of a page, so a page short of memory is known to be (a
//! library's cover tried again later, a page measured not cropped), never taken for one
//! drawn whole without its picture; `draw_or_box`, for a page shown to read, stands a
//! box of the placeholder's gray where the picture goes and the page goes on. A JPEG's
//! and a JPEG 2000's (JPXDecode, 7.4.9) samples are decoded by noface's own decoders to
//! no more grays than they're drawn at, a JPEG 2000's components taken as the
//! dictionary's colour space says (7.4.9) and its work taken from the page's budget as
//! it's done; its own opacity (`/SMaskInData`) is its soft mask, made as any picture's
//! mask is. A CCITT picture's (CCITTFaxDecode, 7.4.6) rows are decoded one at a time by
//! noface's own decoder (pdf/ccitt.zig) into no more grays than it's drawn at, each
//! the mean of the samples it stands for, so a scan's thin strokes keep their share
//! however small it's drawn, its work taken from the page's budget as it's done. A
//! JBIG2 picture's page (JBIG2Decode, 7.4.7) is decoded whole by noface's own decoder
//! (pdf/jbig2.zig), its `/JBIG2Globals` segments first, in memory of its own counted
//! against what a picture may unpack to, its work taken from the page's budget, then
//! made grays a row at a time as a CCITT picture's are.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const pdf_content = @import("../pdf/content.zig");
const pdf_object = @import("../pdf/object.zig");
const pdf_filters = @import("../pdf/filters.zig");
const ccitt = @import("../pdf/ccitt.zig");
const jbig2 = @import("../pdf/jbig2.zig");
const sample = pdf_filters.sample;
const image = @import("../gfx/image.zig");
const jpeg = @import("../gfx/jpeg.zig");
const jpx = @import("../gfx/jpx.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const Page = @import("../gfx/page.zig").Page;
const luma = @import("../gfx/decoded.zig").luma;
const image_pixels_max = @import("../gfx/decoded.zig").pixels_max;
const image_side_max = @import("../gfx/decoded.zig").side_max;
const placeholder_gray = @import("../gfx/decoded.zig").placeholder_gray;
const color = @import("color.zig");
const painter_mod = @import("painter.zig");
const xref = @import("../pdf/xref.zig");
const raster = @import("../gfx/raster.zig");
const page_work = @import("page_work.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;
const Matrix = @import("../pdf/matrix.zig").Matrix;
const Painter = painter_mod.Painter;
const Paint = painter_mod.Paint;
const Laying = painter_mod.Laying;
const Error = pdf_document.Error;

/// The most bytes a picture's samples may take unpacked: half of a page's memory, the
/// rest left for its content, fonts and the grays made of them. A page-sized scan at
/// the highest resolution one uses, a bit a sample, takes a small part of it.
const unpacked_bytes_max: u32 = page_work.page_work_bytes / 2;
/// The most samples a picture may have across or down: as many as its bytes hold at a
/// bit a sample.
const side_max: u32 = unpacked_bytes_max * 8;
/// The most grays a picture's samples are made into: a quarter of a page's memory, a
/// byte each. A picture of more samples is sampled down as it's unpacked, every
/// second, third or so sample of every second, third or so row: no page shows more
/// than a few screens' grays of one picture.
const grays_max: u32 = page_work.page_work_bytes / 4;

comptime {
    assert(unpacked_bytes_max + grays_max <= page_work.page_work_bytes);
    // An inline picture's bytes joined from the parts of a page's content they run
    // across are held to its operator's room: no more than a picture unpacks to
    assert(pdf_content.operands_bytes_max <= unpacked_bytes_max);
    // A screen's worth of grays at least, so a picture filling it is never sampled down
    assert(grays_max >= page_work.device_pixels_most);
    // Making each gray, and reading each unpacked byte, is work a page's budget pays:
    // the most of either fits it
    assert(grays_max * gray_work <= page_work.page_work_max);
    assert(unpacked_bytes_max <= page_work.page_work_max);
}

/// The work making a gray of a picture's samples takes: twice a pixel's blending, as a
/// sample of any depth and space is read, measured.
const gray_work = 2;
/// The work putting a pixel of a picture on the page takes: twice a shape's pixel, as
/// each is placed through the inverse transform before it's blended, measured.
const blit_work = 2;
/// The samples read into pixels' means for a piece of the page's work: a picture's
/// pixel, two pieces (`blit_work`), costs as much as four samples read and summed,
/// measured as a page-sized scan is reduced and a screen of pixels blended.
const samples_per_work = 2;

const Gray = struct { pixels: []const u8, width: u32, height: u32 };

/// The work making a picture's grays takes past its samples: a decoder made ready and its
/// tables read, measured as a page of thousands of tiny pictures, each its own, drew.
const picture_work_least = 1 << 11;

/// A page's pictures' grays, made once a page however often the page draws each: by
/// where its data is, and, for a codec that decodes to the size it's drawn at, the most
/// grays it was made for (a JPEG drawn at another size is made again at that one; any
/// other picture's grays are the same at every size, made once).
pub const Made = std.AutoHashMapUnmanaged(MadeKey, Making);

/// What making a picture's grays came to: made; passed over each time it's drawn; or
/// short of the page's memory, as each drawing of it after is too.
const Making = union(enum) { made: Gray, passed_over, short_of_memory };

const MadeKey = struct {
    /// The data's address: one stream's or inline picture's, for the page.
    data: usize, // usize: an address
    /// The most grays it's made for when its codec decodes to that (`made_for`), else 0.
    wanted: u64,
    part: Part,
};

/// What of a picture's data its grays are made of: the picture, or a JPEG 2000's
/// opacity channel (11.6.5.3, `/SMaskInData`), its soft mask.
const Part = enum { picture, opacity };
/// A JPEG is decoded to at most this many times the pixels it's drawn on: twice its
/// drawn width and height, so sampling it down stays smooth, never more than it shows.
const decoded_per_drawn = 4;
/// The values a byte sample may take.
const byte_values = std.math.maxInt(u8) + 1;

/// A picture to draw: an XObject's stream `Do` named, or an inline picture, its data
/// already decrypted with the content stream.
pub const Source = union(enum) { stream: xref.Stream, inline_image: pdf_content.Inline };

/// What drawing a picture can fail with, memory running out aside: `draw_or_box`'s
/// errors, whose exhaustive switch on `draw`'s says they're all of the rest.
pub const BoxedError = error{ Malformed, Unsupported, TooLarge };

/// Draws a picture through `ctm` in `paint`'s clip; what it reads, read into the
/// painter's work memory. One whose data can't be read, or is past what a picture may
/// unpack to or what's left of the page's budget, is passed over and the rest of the page
/// drawn. Drawn whole, or memory running out goes up: never a page without its picture.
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
            try draw_inline(painter, spaces, doc, ctm, paint, resources, inline_image);
        },
    }
}

/// A picture already decoded to grays, `pixels` `width` by `height`, its first row its
/// top, drawn through `ctm` (its unit square onto the page, 8.3.24) in `paint`'s clip
/// as any picture is, each pixel the mean of the samples its footprint covers: an SVG's
/// `<image>` (svg.zig). Memory running out goes up.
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
    const info: Info = .{
        .width = width,
        .height = height,
        .samples = .{ .colour = .{ .space = .gray, .bits = 8, .named = true } },
        .inverted = false,
    };
    try blit(painter, ctm, paint, info, gray, null);
}

/// `draw`, but every picture appears: one the page's memory can't hold stands as a box
/// of the placeholder's gray where it goes (`placeholder`), so the page goes on. Its
/// errors have no memory running out.
pub fn draw_or_box(
    painter: *Painter,
    made: *Made,
    spaces: *color.Spaces,
    doc: *Document,
    ctm: Matrix,
    paint: *const Paint,
    resources: Dict,
    source: Source,
) BoxedError!void {
    draw(painter, made, spaces, doc, ctm, paint, resources, source) catch |err| switch (err) {
        error.OutOfMemory => placeholder(painter, ctm, paint),
        error.Malformed, error.Unsupported, error.TooLarge => |damaged| return damaged,
    };
}

/// Draws the picture `Do` named, its stream `stream`, its grays made once a page, over
/// what's below as its own mask has it (`masking_of`): passed over with its mask, as
/// one picture, when the mask is passed over.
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
    assert(stream.dict.get("Subtype") != null); // An image, as the walk read it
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

/// The grays of the picture in `stream`, made once a page for each size it's wanted
/// at: null for one passed over (`making_of`), each time it's drawn. Memory running
/// out as it's made goes up, then and each time after.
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
    const data = @intFromPtr(stream.data.ptr);
    const key: MadeKey = .{ .data = data, .wanted = made_for(codec, wanted), .part = part };
    const found = try made.getOrPut(painter.work, key);
    if (!found.found_existing) {
        // Short of memory until it's made: none half made, and memory running out as
        // it's made is what each drawing of it after meets too
        found.value_ptr.* = .short_of_memory;
        const asked: Asked = .{ .wanted = wanted, .part = part };
        found.value_ptr.* = try making_of(painter, doc, info, stream, asked);
    }
    assert(made.count() > 0);
    return switch (found.value_ptr.*) {
        .made => |gray| gray,
        .passed_over => null,
        .short_of_memory => error.OutOfMemory,
    };
}

/// What a picture's grays depend on of the `wanted` it's drawn for, as `gray_of` makes
/// them: a JPEG's, a JPEG 2000's, a CCITT and a JBIG2 picture's are decoded to it, every
/// other picture's samples unpacked whole.
fn made_for(codec: ?pdf_filters.Codec, wanted: u64) u64 {
    assert(wanted > 0);
    const scaled = codec orelse return 0;
    return switch (scaled) {
        .dct, .jpx, .ccitt, .jbig2 => wanted,
    };
}

/// What a picture's own mask is read with: the document, the colour spaces the page has
/// read, the resources its picture was named in, and the most grays the picture was
/// made into.
const Masked = struct {
    doc: *Document,
    spaces: *color.Spaces,
    resources: Dict,
    wanted: u64,
};

/// How much of each of a picture's pixels covers what's below, as its own mask gives
/// it (8.9.6): a gray a pixel of the mask, which has its own size, read across the
/// picture's unit square as the picture's own grays are.
const Alpha = struct {
    gray: Gray,
    /// A soft mask's grays are each pixel's share (11.6.5.3); an image mask's are a
    /// stencil's, painted where 0 and left where not (8.9.6.3).
    kind: enum { soft, stencil },
    /// The gray of a soft mask's `/Matte`: the colour the picture's own were
    /// premultiplied with by its mask (11.6.5.3), taken back out where it's drawn.
    matte: ?f32,

    /// The picture's gray `value` at `across`, `up` its unit square, as drawn under its
    /// mask, read over the pixel's footprint `reach` as the picture is: its matte taken
    /// back out, and the share of it that covers what's below.
    fn applied(alpha: *const Alpha, value: u8, at: [2]f32, reach: [2]f32) Covering {
        const gray = alpha.gray;
        const none: Covering = .{ .value = value, .share = 0 }; // Outside its mask
        const columns = columns_at(gray, at[0], reach[0]) orelse return none;
        const rows = rows_at(gray, at[1], reach[1]) orelse return none;
        return alpha.covered(value, mean(gray, columns, rows));
    }

    /// The picture's gray `value` as drawn under its mask where the mask's mean is
    /// `masking`: its matte taken back out, and the share of it that covers what's below.
    fn covered(alpha: *const Alpha, value: u8, masking_gray: u8) Covering {
        const masking = @as(f32, @floatFromInt(masking_gray)) / std.math.maxInt(u8);
        const share: f32 = switch (alpha.kind) {
            .soft => masking,
            .stencil => 1 - masking, // Painted where 0
        };
        assert(share >= 0);
        assert(share <= 1);
        const matte = alpha.matte orelse return .{ .value = value, .share = share };
        if (!(share > 0)) return .{ .value = value, .share = 0 };
        // The colour c = m + (c' - m) / a, as the stored c' = m + a (c - m) was made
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

/// The mask an image XObject's `stream` gives its picture (8.9.6): a JPEG 2000's own
/// opacity when `/SMaskInData` says it has one (11.6.5.3), which a reader takes over
/// `/SMask`; else its soft mask (`/SMask`), which a reader takes over any other, else
/// its image mask (`/Mask` as a stream, 8.9.6.3); each made as a picture is, its grays
/// within the same limits and kept once a page as a picture's are (`made_gray`). None
/// for a picture without one, for a stencil, which is a mask itself, and for one
/// naming no stream or one that isn't an image mask. Memory running out goes up.
fn masking_of(
    painter: *Painter,
    made: *Made,
    masked: *const Masked,
    stream: xref.Stream,
    info: Info,
) Error!Masking {
    const dict = stream.dict;
    assert(masked.wanted > 0);
    assert(dict.get("Subtype") != null); // An image's, as the walk read it
    if (info.samples == .stencil) return .none;
    const doc = masked.doc;
    const work = painter.work;
    if (try opacity_in_data(doc, dict)) |premultiplied| {
        const gray = try made_gray(painter, made, doc, info, stream, masked.wanted, .opacity) orelse
            return .passed_over;
        // Premultiplied, its colours are with black: a matte of 0 (11.6.5.3)
        const matte: ?f32 = if (premultiplied) 0 else null;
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
    const image_mask = try mask_stream(doc, work, dict, "Mask") orelse return .none;
    const mask_info = try Info.of(doc, work, masked.spaces, image_mask.dict, masked.resources);
    if (mask_info.samples != .stencil) return .none; // Not an image mask
    const wanted = masked.wanted;
    const gray = try made_gray(painter, made, doc, mask_info, image_mask, wanted, .picture) orelse
        return .passed_over;
    return .{ .alpha = .{ .gray = gray, .kind = .stencil, .matte = null } };
}

/// Whether a JPEG 2000 picture's own data holds its opacity (7.4.9, `/SMaskInData` 1),
/// or its opacity with its colours premultiplied by it (2): null for neither, or for
/// another codec, which has none.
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
    if (given != .ref) return null; // A stream is only ever given by reference (7.3.8)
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
        .stencil => return null, // A stencil has no mask of its own (`masking_of`)
        .colour => |colour| colour,
    };
    if (matte.array.len != colour.space.components()) return null;
    const gray = color.of(colour.space, matte.array);
    assert(gray <= std.math.maxInt(u8));
    return @floatFromInt(gray);
}

/// An XObject picture's grays made, or passed over: damaged, too large to unpack, or
/// past the page's budget. Memory running out goes up.
fn making_of(
    painter: *Painter,
    doc: *Document,
    info: Info,
    stream: xref.Stream,
    asked: Asked,
) Error!Making {
    const limit = unpacked_limit(painter) orelse return .passed_over;
    const unpacked = doc.decoded(painter.work, stream, limit) catch |err| {
        try pdf_document.pass_over(err); // Damaged, or too large to unpack
        return .passed_over;
    };
    const gray = try gray_of(painter, doc, info, unpacked, asked) orelse return .passed_over;
    return .{ .made = gray };
}

/// Draws an inline picture, its data already decrypted with the content stream.
// Assertions: it only reads the file's own picture; Info.of and draw check what's ours.
fn draw_inline(
    painter: *Painter,
    spaces: *color.Spaces,
    doc: *Document,
    ctm: Matrix,
    paint: *const Paint,
    resources: Dict,
    inline_image: pdf_content.Inline,
) Error!void {
    const info = try Info.of(doc, painter.work, spaces, inline_image.dict, resources);
    const limit = unpacked_limit(painter) orelse return;
    const data = inline_image.data;
    const unpacked = doc.unfiltered(painter.work, inline_image.dict, data, limit) catch |err| {
        try pdf_document.pass_over(err); // As `draw_image` passes one over
        return;
    };
    const asked: Asked = .{ .wanted = wanted_of(ctm), .part = .picture };
    const gray = try gray_of(painter, doc, info, unpacked, asked) orelse return;
    try blit(painter, ctm, paint, info, gray, null); // An inline picture has no mask (8.9.7)
}

/// The most grays a picture drawn by `ctm` is made into when its codec can make fewer
/// (a JPEG's): a few for each pixel it covers, so sampling it down stays smooth.
fn wanted_of(ctm: Matrix) u64 {
    const wanted = @min(image_pixels_max, drawn_pixels(ctm) * decoded_per_drawn);
    assert(wanted > 0);
    assert(wanted <= image_pixels_max);
    return wanted;
}

/// The most a picture's samples may unpack to on this page: what its memory holds, and
/// what's left of its budget, each byte a piece of work to read. Null when the page's
/// time is spent.
fn unpacked_limit(painter: *const Painter) ?u32 {
    const limit: u32 = @intCast(@min(unpacked_bytes_max, painter.budget.left));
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
        const width = (try doc.deref(entry_of(dict, "Width", "W"))).number() orelse 0;
        const height = (try doc.deref(entry_of(dict, "Height", "H"))).number() orelse 0;
        const mask = (try doc.deref(entry_of(dict, "ImageMask", "IM")));
        const decode = try doc.deref(entry_of(dict, "Decode", "D"));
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
    const bits = (try doc.deref(entry_of(dict, "BitsPerComponent", "BPC"))).number() orelse 8;
    const named = try doc.deref(entry_of(dict, "ColorSpace", "CS"));
    const space: color.Space = if (named == .name)
        try color.named(doc, work, spaces, resources, inline_space(named))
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

fn entry_of(dict: Dict, long: []const u8, short: []const u8) Object {
    return dict.get(long) orelse dict.get(short) orelse .null;
}

/// An inline picture's abbreviated colour space names, as their full ones.
fn inline_space(named: Object) Object {
    const name = named.name;
    if (std.mem.eql(u8, name, "G")) return .{ .name = "DeviceGray" };
    if (std.mem.eql(u8, name, "RGB")) return .{ .name = "DeviceRGB" };
    if (std.mem.eql(u8, name, "CMYK")) return .{ .name = "DeviceCMYK" };
    return named;
}

/// The picture's grays, a codec's `wanted` at most: its making, each byte unpacked and
/// each gray made pieces of the page's work, asked for before. Null for one passed
/// over: a picture that can't be decoded, short data, or past the page's budget. `doc`
/// holds what a codec's parameters name: a JBIG2 picture's globals.
fn gray_of(
    painter: *Painter,
    doc: *Document,
    info: Info,
    unpacked: pdf_document.Decoded,
    asked: Asked,
) error{OutOfMemory}!?Gray {
    assert(info.bits() >= 1);
    assert(info.components() >= 1);
    if (info.width == 0 or info.height == 0) return null;
    const cost = picture_work_least + unpacked.bytes.len;
    if (!painter.budget.spend(cost)) return null; // The page's time spent
    const gray: Gray = if (unpacked.undecoded) |codec| switch (codec) {
        .dct, .jpx => |coded| try decoded(painter, info, coded, unpacked.bytes, asked) orelse
            return null,
        .ccitt => try ccitt_gray(painter, info, unpacked, asked) orelse return null,
        .jbig2 => try jbig2_gray(painter, doc, info, unpacked, asked) orelse return null,
    } else try samples(painter, info, unpacked.bytes) orelse return null;
    if (asked.part == .opacity) assert(unpacked.undecoded == .jpx);
    assert(gray.pixels.len == @as(u64, gray.width) * gray.height);
    return gray;
}

/// A CCITT picture's grays (7.4.6): its rows decoded one at a time (pdf/ccitt.zig), each
/// gray the mean of the square of samples it stands for, as few as `asked` wants, so a
/// scan's thin strokes keep their share however small it's drawn and none of it is held
/// whole. Its samples are a bit each, as the filter always gives them whatever
/// `/BitsPerComponent` says (8.9.5.1), a black pixel the sample `/BlackIs1` says, drawn
/// as the picture draws that sample (`ink_of`). Rows past the last the data gives (its
/// end, its end of block, a damaged row past those `/DamagedRowsBeforeError` stands in
/// for) are white, as is a row past its `/Columns`: what the data gave is drawn. Each
/// code read and each square a run reaches is a piece of the page's work, taken as it's
/// done. Null past what's left, for a colour space of more than one component, which a
/// bit a pixel can't be, or for a `/Columns` no row may have.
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
    const most = @min(asked.wanted, grays_max, painter.budget.left / gray_work);
    if (most == 0) return null;
    const unpacking: Unpacking = .of(info, most);
    const count = @as(u64, unpacking.width) * unpacking.height;
    if (!painter.budget.spend(count * gray_work)) return null; // The page's time spent
    const out = try painter.work.alloc(u8, @intCast(count));
    const work = painter.work;
    var decoder: ccitt.Decoder = try .init(work, unpacked.bytes, params);
    defer decoder.deinit(work);
    var rows: CcittRows = .{ .decoder = &decoder };
    // Its rows reach no further than its `/Columns`: white past them
    const reach = @min(info.width, params.columns);
    const bilevel: Bilevel = .{ .info = info, .reach = reach, .ink = ink, .unpacking = unpacking };
    if (!try bilevel_grays(painter, &bilevel, &rows, out)) {
        painter.work.free(out);
        return null;
    }
    assert(count <= most);
    return .{ .pixels = out, .width = unpacking.width, .height = unpacking.height };
}

/// A CCITT picture's rows, decoded one at a time, each with the pieces of work its codes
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

/// The pieces of the page's work each code a CCITT picture's rows are read by takes, as
/// does each row begun: measured against a piece's 1.74 ns (gfx/jpx.zig
/// `pass_sample_work`) as the pdf.js corpus's scans (perf_codecs_ccitt, issue1015,
/// issue5747, issue8076, issue10880) and a page of text scanned at 600 dpi decode, 6 to
/// 15 ns a code with the rows' making ready: 8.6 pieces at the most, rounded up, so the
/// budget sees more than is done, never less.
const ccitt_code_work = 9;
/// The pieces each square of its grays a bilevel picture's row's black run reaches takes:
/// under 0.3 ns, measured with a CCITT picture's codes, so a piece is more than it takes.
const bilevel_square_work = 1;

/// A JBIG2 picture's grays (7.4.7): its page decoded whole (pdf/jbig2.zig), the
/// segments of its `/JBIG2Globals` stream first, in memory of its own counted against
/// what a picture may unpack to and all given back once its grays are made; then its
/// rows made grays as a CCITT picture's are, each gray the mean of the square of samples
/// it stands for. A black pixel (a JBIG2 1, 5.6) is a 0 sample, as the filter gives its
/// data, so DeviceGray draws it black, drawn as the picture draws that sample
/// (`ink_of`). Rows and columns past the page the data gives are white. Its decoding's
/// work is taken from the page's budget, as the decoder counts it. Null past what's left,
/// for a colour space of more than one component, for globals that can't be read, and
/// for a page past its memory or of no page information.
fn jbig2_gray(
    painter: *Painter,
    doc: *Document,
    info: Info,
    unpacked: pdf_document.Decoded,
    asked: Asked,
) error{OutOfMemory}!?Gray {
    assert(unpacked.undecoded == .jbig2);
    assert(info.width > 0);
    const ink = ink_of(info, false) orelse return null;
    const globals = jbig2_globals(painter, doc, unpacked.codec_params) catch |err| {
        try pdf_document.pass_over(err); // Damaged, or too large to unpack
        return null;
    };
    var memory: jbig2.Memory = .init(painter.work, unpacked_bytes_max);
    defer memory.deinit();
    var work: jbig2.Work = .{ .left = painter.budget.left * jbig2_work_per / jbig2_work };
    const page = try jbig2.decode(&memory, globals, unpacked.bytes, &work) orelse return null;
    const pieces = div_ceil(u64, work.done * jbig2_work, jbig2_work_per);
    if (!painter.budget.spend(pieces)) return null; // As counted
    const most = @min(asked.wanted, grays_max, painter.budget.left / gray_work);
    if (most == 0) return null;
    const unpacking: Unpacking = .of(info, most);
    const count = @as(u64, unpacking.width) * unpacking.height;
    if (!painter.budget.spend(count * gray_work)) return null; // The page's time spent
    const out = try painter.work.alloc(u8, @intCast(count));
    const changes = try painter.work.alloc(u32, page.width + 1);
    defer painter.work.free(changes);
    var rows: Jbig2Rows = .{ .page = &page, .changes = changes };
    const reach = @min(info.width, page.width);
    const bilevel: Bilevel = .{ .info = info, .reach = reach, .ink = ink, .unpacking = unpacking };
    if (!try bilevel_grays(painter, &bilevel, &rows, out)) {
        painter.work.free(out);
        return null;
    }
    assert(count <= most);
    return .{ .pixels = out, .width = unpacking.width, .height = unpacking.height };
}

/// The pieces of the page's work `jbig2_work_per` pieces of a JBIG2 decoding's take
/// (pdf/jbig2.zig `Work`, an arithmetic decision's time): measured against a piece's
/// 1.74 ns (gfx/jpx.zig `pass_sample_work`) as the pdf.js corpus's JBIG2 pictures (its
/// bitmap-* suite, issue12963, perf_codecs_jbig2) and page-sized scans jbig2enc coded
/// generic, typical and by symbols decode, built with the app's own safety checks as the
/// device runs it: 2.0 to 2.86 ns a piece of theirs, 1.64 pieces at the most, rounded up
/// to 5/3, so the budget sees more than is done, never less.
const jbig2_work = 5;
const jbig2_work_per = 3;

/// A JBIG2 picture's global segments (7.4.7, table 12): its `/JBIG2Globals` stream's
/// data, that stream's own filters undone; none when its `/DecodeParms` names none.
fn jbig2_globals(painter: *Painter, doc: *Document, codec_params: ?Object) Error![]const u8 {
    const params = codec_params orelse return &.{};
    if (params != .dict) return &.{};
    const given = params.dict.get("JBIG2Globals") orelse return &.{};
    if (given != .ref) return error.Malformed; // A stream is only given by reference (7.3.8)
    const stream = try doc.stream(painter.work, given.ref) orelse return error.Malformed;
    const limit = unpacked_limit(painter) orelse return error.TooLarge;
    const decoded_globals = try doc.decoded(painter.work, stream, limit);
    if (decoded_globals.undecoded != null) return error.Unsupported; // Segments, not a picture
    assert(decoded_globals.bytes.len <= @max(limit, stream.data.len));
    return decoded_globals.bytes;
}

/// A decoded JBIG2 page's rows, one at a time, each read into its changing elements:
/// each byte read and each changing element found a piece of work.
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
        return .{ .changes = rows.changes[0..count], .work = page.stride + count };
    }
};

/// The changing elements of a row of `width` bits, the first pixel the highest bit of
/// its byte, 1 black, into `out`: their count. Each found as the first bit of its byte
/// that differs from the colour the row is in.
fn changes_of(row: []const u8, width: u32, out: []u32) u32 {
    assert(out.len >= @as(u64, width));
    var count: u32 = 0;
    var x: u32 = 0;
    // A byte or a changing element a turn
    assert(width < std.math.maxInt(u32) / 2);
    for (0..2 * width + 1) |_| {
        if (x >= width) break;
        const same: u8 = if (count % 2 == 1) 0xff else 0;
        const differing = (row[x / 8] ^ same) & (@as(u8, 0xff) >> @intCast(x % 8));
        if (differing == 0) {
            x = (x / 8 + 1) * 8;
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

/// A bilevel picture's row, as its changing elements (each where its colour turns, the
/// first to black, as pdf/ccitt.zig gives them; null past its last row), and the pieces
/// of the page's work making it took.
const Row = struct { changes: ?[]const u32, work: u64 };

/// What a bilevel picture's grays are made of its rows by: its size, how far its rows
/// reach (white past it), the grays its pixels are, and the squares each gray is.
const Bilevel = struct { info: Info, reach: u32, ink: Ink, unpacking: Unpacking };

/// `out`, the grays `bilevel.unpacking` makes of a bilevel picture's rows, given one at a
/// time by `rows` (`CcittRows`, `Jbig2Rows`): each square's black samples counted as its
/// rows come, then made its gray, the rows after the last white. False when the page's
/// time runs out first.
fn bilevel_grays(
    painter: *Painter,
    bilevel: *const Bilevel,
    rows: anytype,
    out: []u8,
) error{OutOfMemory}!bool {
    const unpacking = bilevel.unpacking;
    const info = bilevel.info;
    assert(out.len == @as(u64, unpacking.width) * unpacking.height);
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
            if (ended) break; // The rows after are white
            const row = rows.next();
            const changes = row.changes orelse &.{};
            const reached = add_blacks(blacks, changes, bilevel.reach, step);
            const cost = row.work + reached * bilevel_square_work;
            if (!painter.budget.spend(cost)) return false; // The page's time spent
            ended = row.changes == null;
        }
        const line = out[square_y * unpacking.width ..][0..unpacking.width];
        squares_gray(line, blacks, info.width, step, rows_count, bilevel.ink);
    }
    return true;
}

/// One row's black samples added to the squares they fall in, `step` samples a side:
/// its black runs, from each changing element at an even place to the next or the row's
/// end, cut at `reach`. The squares the runs reach, counted: the work it took.
fn add_blacks(blacks: []u64, changes: []const u32, reach: u32, step: u32) u64 {
    assert(step > 0);
    assert(reach <= @as(u64, blacks.len) * step);
    var reached: u64 = 0;
    var index: u32 = 0;
    while (index < changes.len) : (index += 2) {
        const first = changes[index];
        const end = if (index + 1 < changes.len) @min(reach, changes[index + 1]) else reach;
        if (first >= end) break; // Past `reach`, as every run after it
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
        const across = @min(step, width - @as(u32, @intCast(square)) * step);
        gray.* = ink.mean(black, @as(u64, across) * rows);
    }
}

/// The grays a bilevel picture's white and black pixels are drawn in.
const Ink = struct {
    white: u8,
    black: u8,

    /// The mean of `samples` pixels, `black` of them black, rounded to a gray.
    fn mean(ink: Ink, black: u64, samples_count: u64) u8 {
        assert(samples_count > 0);
        assert(black <= samples_count);
        const white = samples_count - black;
        const sum = @as(u64, ink.white) * white + @as(u64, ink.black) * black;
        const gray = (sum + samples_count / 2) / samples_count;
        assert(gray <= std.math.maxInt(u8));
        return @intCast(gray);
    }
};

/// The grays a CCITT picture's pixels are drawn in: a black pixel the sample
/// `black_is_1` says (a 1, else a 0), a white one the other, each read as a sample of a
/// bit is read for any picture (`any_samples`: through `/Decode`, by its colour space or
/// as a stencil's). Null for a space of more than one component.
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
    any_samples(&grays, both, .{ .step = 1, .width = 2, .height = 1 }, 1, &zero_then_one);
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

/// The pixels a picture placed by `ctm` covers: its unit square's area on the page.
fn drawn_pixels(ctm: Matrix) u64 {
    const area = @abs(ctm.a * ctm.d - ctm.b * ctm.c);
    // A NaN or a picture past the screen many times over: decoded as big as it may be
    if (!(area < @as(f32, @floatFromInt(image_pixels_max)))) return image_pixels_max;
    const pixels: u64 = @intFromFloat(@ceil(area));
    assert(pixels <= image_pixels_max);
    return @max(1, pixels);
}

/// What a picture's grays are asked for: the most there may be, as `wanted_of` has it,
/// and what of its data they're made of.
const Asked = struct { wanted: u64, part: Part };

/// The JPEG or JPEG 2000 picture in `bytes`, decoded to no more than `asked`'s grays:
/// shrunk by its DCT, or by leaving out its wavelet's finest levels, when it's drawn
/// small, as a page measured for its margins is. Its samples read as a PDF stores them
/// (8.9.5.2): its components as they are, through `/Decode` (which a JPEG 2000's only
/// go through as a stencil's, table 89), a CMYK picture's inks never taken as turned
/// round unless `/Decode` says so. Each gray it makes is a piece of the page's work, and
/// a JPEG 2000's decoding takes its own from the page's budget as it's done (gfx/jpx.zig
/// `Reading`); past what's left, passed over, as is one that can't be decoded. One
/// memory won't hold even made smaller goes up.
fn decoded(
    painter: *Painter,
    info: Info,
    codec: pdf_filters.Codec,
    bytes: []const u8,
    asked: Asked,
) error{OutOfMemory}!?Gray {
    assert(asked.wanted > 0);
    if (asked.part == .opacity) assert(codec == .jpx);
    const most = @min(asked.wanted, painter.budget.left / gray_work);
    if (most == 0) return null;
    const decoded_inverted = codec == .dct or info.samples == .stencil;
    const colour: jpeg.ColourReading = if (info.inverted and decoded_inverted) .inverted else .raw;
    const made_or = switch (codec) {
        .dct => image.decode_gray_from(painter.work, .{ .bytes = bytes, .colour = colour }, most),
        .jpx => image.decode_jpx_gray(painter.work, bytes, .{
            .colour = colour,
            .components = components_of(info, asked.part),
            .budget = painter.budget,
        }, most),
        .ccitt, .jbig2 => unreachable, // Bilevel: `gray_of` makes their grays a row at a time
    };
    const made = made_or catch |err| switch (err) {
        error.Undecodable => return null, // Damaged, past what's decoded or the page's time
        error.OutOfMemory => return error.OutOfMemory,
    };
    assert(made.pixels.len == @as(u64, made.width) * made.height);
    assert(made.pixels.len <= most);
    // The page's time spent decoding it, its grays not made after all
    if (!painter.budget.spend(made.pixels.len * gray_work)) return null;
    switch (info.samples) {
        .stencil => stencil_of_gray(made.pixels),
        .colour => {},
    }
    return .{ .pixels = made.pixels, .width = made.width, .height = made.height };
}

/// What a JPEG 2000's components are taken as (7.4.9): its opacity alone, for its soft
/// mask; as the dictionary's colour space says, when it names one of gray, RGB or CMYK
/// (by name or by an ICC profile's count of components) or an indexed one; else as the
/// file's own colour says.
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

/// How a picture's samples are made grays: in squares of `step` samples a side, `width`
/// by `height` of them, a gray each: the first sample of each, unpacked (`samples`), or
/// the mean of all of them, a CCITT picture's (`ccitt_gray`).
const Unpacking = struct {
    step: u32,
    width: u32,
    height: u32,

    /// The fewest steps that make `info`'s samples no more than `most` grays.
    fn of(info: Info, most: u64) Unpacking {
        assert(info.width > 0);
        assert(info.height > 0);
        assert(most > 0);
        // A step more each turn: past the longer side, a gray alone
        for (1..@max(info.width, info.height) + 1) |step_count| {
            const step: u32 = @intCast(step_count);
            const width: u32 = @intCast(div_ceil(u64, info.width, step));
            const height: u32 = @intCast(div_ceil(u64, info.height, step));
            if (@as(u64, width) * height <= most) {
                return .{ .step = step, .width = width, .height = height };
            }
        } else unreachable; // One gray for the whole picture is within any limit
    }
};

/// The raw samples as one gray a pixel: each pixel's components read at their depth
/// and made a gray by the picture's colour space, sampled down as `Unpacking` says.
/// Byte samples of gray, an index or RGB, read as they are (no `/Decode` turning them
/// round), every one of them, are the most common by far, and are read a byte at a time
/// through tables instead. Null for short data, or grays past the page's budget:
/// passed over. Grays the page's memory can't hold go up as memory run out.
fn samples(painter: *Painter, info: Info, bytes: []const u8) error{OutOfMemory}!?Gray {
    assert(info.width > 0);
    assert(info.height > 0);
    const per = info.components();
    const row_bits = @as(u64, info.width) * per * info.bits();
    const row_bytes = div_ceil(u64, row_bits, 8);
    if (row_bytes * info.height > bytes.len) return null; // Short data: not drawn
    const unpacking: Unpacking = .of(info, grays_max);
    const count = @as(u64, unpacking.width) * unpacking.height;
    // Every sample a byte, every one read: a byte a component, a pixel's gray found by
    // its bytes as the space makes it, read through a table when a pixel is one byte
    const bytewise = info.bits() == 8 and !info.inverted and unpacking.step == 1;
    const read = reading_of(info.samples, bytewise);
    const making = switch (read) {
        .table, .rgb => 0,
        .each => |space| color.work_of(space),
    };
    // The page's time spent
    if (!painter.budget.spend(count * (gray_work + making))) return null;
    const out = try painter.work.alloc(u8, @intCast(count));
    const gray: Gray = .{ .pixels = out, .width = unpacking.width, .height = unpacking.height };
    switch (read) {
        .table => |space| through_table(out, bytes[0..out.len], &byte_table(space)),
        .rgb => rgb_bytes(out, bytes[0 .. out.len * 3]),
        .each => any_samples(out, info, unpacking, row_bytes, bytes),
    }
    assert(out.len == @as(u64, gray.width) * gray.height);
    assert(per >= 1);
    return gray;
}

/// How a picture's samples are made grays: through a table of each byte's gray, as
/// bytes of RGB, or each pixel read and made a gray by its space.
const Reading = union(enum) { table: color.Space, rgb, each: color.Space };

/// How samples are read, `bytewise` when every one is a byte and each is read: a
/// stencil's and those of any other depth each, a pixel of one byte through a table.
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

/// The gray of each byte sample of a space of one component, as `any_samples` makes it:
/// an index its table's, any other its share of its range.
fn byte_table(space: color.Space) [byte_values]u8 {
    assert(space.components() == 1);
    if (space == .indexed) return space.indexed.*;
    var table: [byte_values]u8 = undefined;
    const span = space.range(0);
    const most: f64 = std.math.maxInt(u8);
    for (&table, 0..) |*gray, value| {
        const share = @as(f64, @floatFromInt(value)) / most;
        gray.* = color.of_numbers(space, &.{span[0] + share * (span[1] - span[0])});
    }
    if (space == .gray) assert(table[0] == 0);
    return table;
}

/// Byte samples of one component, rows packed with nothing between, each the gray
/// `table` gives it.
fn through_table(out: []u8, bytes: []const u8, table: *const [byte_values]u8) void {
    assert(out.len == bytes.len);
    assert(out.len > 0);
    for (out, bytes) |*gray, value| gray.* = table[value];
}

/// RGB byte samples, three a pixel, each pixel's gray its `luma`, as `color.of` makes
/// an RGB colour's.
fn rgb_bytes(out: []u8, bytes: []const u8) void {
    assert(out.len * 3 == bytes.len);
    for (out, 0..) |*gray, index| {
        const rgb = bytes[index * 3 ..][0..3];
        gray.* = luma(rgb[0], rgb[1], rgb[2]);
    }
}

/// Samples of any depth and colour space, every `unpacking.step`th of every so many
/// rows, each component read at its depth, made a share of the most it can be (or
/// the other way round, under `/Decode [1 0]`, an index counted from the last) across
/// its range in the space, and the pixel's components made a gray by the space.
fn any_samples(
    out: []u8,
    info: Info,
    unpacking: Unpacking,
    row_bytes: u64,
    bytes: []const u8,
) void {
    assert(out.len == @as(u64, unpacking.width) * unpacking.height);
    assert(row_bytes * info.height <= bytes.len);
    const per = info.components();
    const bits = info.bits();
    const most_value = (@as(u32, 1) << @intCast(bits)) - 1;
    const most: f64 = @floatFromInt(most_value);
    // Each component's range: an index's its own bits' (8.9.5.2), a stencil's 0 to 1
    var spans: [color.components_max][2]f64 = @splat(.{ 0, 1 });
    switch (info.samples) {
        .stencil => {},
        .colour => |colour| for (spans[0..per], 0..) |*span, k| {
            const space = colour.space;
            span.* = if (space == .indexed) .{ 0, most } else space.range(@intCast(k));
        },
    }
    var components: [color.components_max]f64 = undefined;
    for (0..unpacking.height) |out_y| {
        const y = out_y * unpacking.step;
        const row = bytes[@intCast(y * row_bytes)..][0..@intCast(row_bytes)];
        for (0..unpacking.width) |out_x| {
            const x = out_x * unpacking.step;
            for (0..per) |k| {
                const stored = sample(row, (x * per + k) * bits, bits);
                const value = if (info.inverted) most_value - stored else stored;
                const unit = @as(f64, @floatFromInt(value)) / most;
                components[k] = spans[k][0] + unit * (spans[k][1] - spans[k][0]);
            }
            out[out_y * unpacking.width + out_x] = switch (info.samples) {
                .stencil => if (components[0] == 0) 0 else std.math.maxInt(u8),
                .colour => |colour| color.of_numbers(colour.space, components[0..per]),
            };
        }
    }
}

/// The picture drawn through the transform, under its own mask when it has one: its
/// unit square's corners bound the pixels it may touch, and each of those is sampled
/// through the inverse, each a piece of the page's work.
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
    if (alpha != null) assert(info.samples != .stencil); // A stencil is a mask itself
    const placed = placed_of(painter, ctm, paint.clip) orelse return;
    if (ctm.b == 0 and ctm.c == 0) {
        return blit_upright(painter, paint, info, gray, alpha, placed);
    }
    // Turned or slanted: each pixel reads the samples its footprint covers, its mask's too
    var read = footprint_samples(gray, placed.reach);
    if (alpha) |masking| read += footprint_samples(masking.gray, placed.reach);
    const area = @as(u64, placed.held.x1 - placed.held.x0) * (placed.held.y1 - placed.held.y0);
    // The page's time spent
    if (!painter.budget.spend(div_ceil(u64, area * read, samples_per_work))) return;
    blit_each(painter, paint, info, gray, alpha, placed);
}

/// What stands where a picture the page's memory can't hold goes: its unit square
/// through `ctm`, clipped as the picture would be, in the gray an EPUB's picture that
/// can't be drawn stands in (image.zig `placeholder`). Placed and blended as a picture
/// of that one gray is, through the same steps, in none of the page's memory.
fn placeholder(painter: *Painter, ctm: Matrix, paint: *const Paint) void {
    const placed = placed_of(painter, ctm, paint.clip) orelse return;
    const gray: Gray = .{ .pixels = &placeholder_pixels, .width = 1, .height = 1 };
    blit_each(painter, paint, placeholder_info, gray, null, placed);
}

/// The placeholder as a picture: one sample of its gray.
const placeholder_pixels = [1]u8{placeholder_gray};
const placeholder_info: Info = .{
    .width = placeholder_pixels.len,
    .height = 1,
    .samples = .{ .colour = .{ .space = .gray, .bits = 8, .named = true } },
    .inverted = false,
};

/// Where a picture placed by `ctm` lands: the pixels inside its clip's rectangle its
/// unit square's corners bound, the transform back from the page into its square, and
/// how far a pixel's footprint reaches from its centre across and up the square.
const Placed = struct { inverse: Matrix, held: raster.Box, reach: [2]f32 };

/// Where a picture placed by `ctm` lands, its pixels' work paid from the page's budget.
/// Null when it lands on none, is squashed to nothing, or the page's time is spent.
fn placed_of(painter: *Painter, ctm: Matrix, clip: painter_mod.Clip) ?Placed {
    const determinant = ctm.a * ctm.d - ctm.b * ctm.c;
    if (!(@abs(determinant) > squashed_area)) return null; // Squashed to nothing: none drawn
    const inverse = ctm.inverted().?; // Not flat, as just checked
    const inf = std.math.inf(f32);
    var bounds = [4]f32{ inf, inf, -inf, -inf };
    for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |corner| {
        const point = ctm.apply(corner[0], corner[1]);
        bounds = .{
            @min(bounds[0], point[0]), @min(bounds[1], point[1]),
            @max(bounds[2], point[0]), @max(bounds[3], point[1]),
        };
    }
    const width = painter.page.width;
    const height = painter.page.height;
    const held: raster.Box = .{
        .x0 = @max(clip.x0, raster.whole_pixel(bounds[0], width, .down)),
        .y0 = @max(clip.y0, raster.whole_pixel(bounds[1], height, .down)),
        .x1 = @min(clip.x1, raster.whole_pixel(bounds[2], width, .down) + 1),
        .y1 = @min(clip.y1, raster.whole_pixel(bounds[3], height, .down) + 1),
    };
    if (held.x0 >= held.x1 or held.y0 >= held.y1) return null;
    const area = @as(u64, held.x1 - held.x0) * (held.y1 - held.y0);
    if (!painter.budget.spend(area * blit_work)) return null; // The page's time spent
    assert(held.x1 <= width);
    assert(held.y1 <= height);
    // A pixel's square through the inverse: half of how far its sides take the square
    const reach: [2]f32 = .{
        (@abs(inverse.a) + @abs(inverse.c)) / 2,
        (@abs(inverse.b) + @abs(inverse.d)) / 2,
    };
    return .{ .inverse = inverse, .held = held, .reach = reach };
}

/// The picture onto the pixels it lands on, each the mean of the samples its footprint
/// covers through the inverse, and its mask's share there when it has one, and blended
/// into the clip.
fn blit_each(
    painter: *Painter,
    paint: *const Paint,
    info: Info,
    gray: Gray,
    alpha: ?*const Alpha,
    placed: Placed,
) void {
    const held = placed.held;
    assert(held.x1 <= painter.page.width);
    assert(held.y1 <= painter.page.height);
    var laying: Laying = .of(painter.surface, paint.fill_alpha, paint);
    for (held.y0..held.y1) |y| {
        for (held.x0..held.x1) |x| {
            const across = placed.inverse.apply(centre(@intCast(x)), centre(@intCast(y)));
            const columns = columns_at(gray, across[0], placed.reach[0]) orelse continue;
            const rows = rows_at(gray, across[1], placed.reach[1]) orelse continue;
            const value = mean(gray, columns, rows);
            const covering: Covering = if (alpha) |masking|
                masking.applied(value, across, placed.reach)
            else
                .{ .value = value, .share = 1 };
            put_sample(&laying, paint, info, .{ @intCast(x), @intCast(y) }, covering);
        }
    }
}

/// The area in square pixels a picture's unit square may be squashed to and still be
/// drawn: below it, its transform's inverse is too large for an f32 to place a sample
/// by, and a picture so thin shows nothing anyway.
const squashed_area = 1e-9;

/// The fraction bits of a pixel column's reciprocal (`Reduction.reciprocals`): a sum
/// of every sample of a picture, at most `image_side_max` squared bytes, times one over
/// its count stays inside 64 bits, and a mean's error from it is far below half a gray.
const reciprocal_shift = 48;
/// The counts of rows a reduction keeps its columns' reciprocals for
/// (`Reduction.reciprocals`): the two a window of one height covers.
const reciprocal_sets = 2;

// A reduction's sums are added and scaled with wrapping operators, which these bounds
// keep from ever wrapping: so the app's safe build doesn't check each for overflow,
// which on the device's 32-bit core cost more than the sums, every sample passing
comptime {
    assert(reciprocal_sets == 2); // The one not used last is the other
    // A sum times its reciprocal: at most the most a byte is, times one past the shift
    assert(@as(u128, std.math.maxInt(u8) + 1) << reciprocal_shift <= std.math.maxInt(u64));
    // A row of the picture's columns, each every row of a picture added up, summed along
    const column_most = @as(u128, image_side_max) * std.math.maxInt(u8);
    assert(column_most * image_side_max <= std.math.maxInt(u64));
}

/// A column of the screen that no column of the picture falls in.
const outside: Span = .{ .first = 0, .end = 0 };

/// A picture's samples reduced to the page's pixels a row of them at a time, for an
/// upright placement, whose pixel columns are its x's alone and rows its y's alone: each
/// pixel column's samples found once a picture; then for each pixel row, the picture's
/// rows it covers added sample by sample into one row (`accumulated`, a run the compiler
/// adds many of at once), each pixel column's samples of that summed, and each sum
/// scaled by the reciprocal of the samples in it. A box filter whose work is the samples
/// read and the pixels written; `mean`'s means, as `blit_each` makes them.
const Reduction = struct {
    gray: Gray,
    /// Each pixel column's samples, `outside` where none.
    columns: []Span,
    /// Each pixel column's reciprocal of the samples its mean takes, in fixed point
    /// (`reciprocal_shift`), so a mean is a multiply and a shift: one set of them for
    /// each of two counts of rows, `reciprocal_rows` (0 for none yet). A pixel row
    /// covers the picture's rows a window of one height holds, n or n + 1 of them, fewer
    /// at its edges alone, so the two met last are kept, each made again only as a
    /// third count is met, not each row (made, each is a division a column).
    reciprocals: []u64,
    reciprocal_rows: [reciprocal_sets]u32 = @splat(0),
    /// The set of `reciprocals` used last, kept as a third count's are made.
    reciprocal_latest: u32 = 0,
    /// Each pixel column inside the picture covers one sample of a row: drawn no
    /// smaller across than its samples. One row's means are then its samples, the mean
    /// of one sample being that sample, so they're picked, not summed and scaled.
    single: bool,
    /// Each pixel column's mean over the rows reduced last, rounded to a gray.
    means: []u8,
    /// The rows reduced last, `outside` before any: a pixel row covering the same ones,
    /// drawn larger than its samples, has the same means.
    last: Span = outside,
    /// The rows reduced last, added up, from the picture's column `from` to the last any
    /// pixel column takes.
    accumulated: []u32,
    from: u32,
    /// The rows reduced last summed along from column `from`: each pixel column's sum
    /// the difference of two, found without a loop of its own.
    running: []u64,
    /// The samples one picture row adds to all the pixel columns' sums.
    across: u64 = 0,
    /// The pixel columns inside the picture, by index: one run, as an upright picture's
    /// columns fall in order, those outside it at either end.
    inside: Span = outside,

    comptime {
        // A column of every row of a picture added up fits its sum: no picture is taller
        assert(@as(u64, image_side_max) * std.math.maxInt(u8) <= std.math.maxInt(u32));
    }

    /// `gray` reduced to the pixel columns of `placed`, in `work`.
    fn init(work: std.mem.Allocator, gray: Gray, placed: Placed) error{OutOfMemory}!Reduction {
        const held = placed.held;
        const width = held.x1 - held.x0;
        assert(width > 0);
        assert(gray.height <= image_side_max); // As every picture's grays are made
        const columns = try work.alloc(Span, width);
        const reciprocals = try work.alloc(u64, width * reciprocal_sets);
        const any_y = centre(held.y0); // Its share of a column is nothing, whatever it is
        var from: u32 = gray.width;
        var to: u32 = 0;
        var across: u64 = 0;
        var inside: Span = .{ .first = width, .end = 0 };
        for (columns, held.x0.., 0..) |*column, x, index| {
            const at = placed.inverse.apply(centre(@intCast(x)), any_y)[0];
            column.* = columns_at(gray, at, placed.reach[0]) orelse outside;
            const count = column.end - column.first;
            across += count;
            if (count > 0) {
                from = @min(from, column.first);
                inside.first = @min(inside.first, @as(u32, @intCast(index)));
                inside.end = @intCast(index + 1);
            }
            to = @max(to, column.end);
        }
        inside.first = @min(inside.first, inside.end);
        from = @min(from, to);
        const reduction: Reduction = .{
            .gray = gray,
            .columns = columns,
            .reciprocals = reciprocals,
            .single = across == inside.end - inside.first,
            .means = try work.alloc(u8, width),
            .accumulated = try work.alloc(u32, to - from),
            .running = try work.alloc(u64, to - from + 1),
            .from = from,
            .across = across,
            .inside = inside,
        };
        for (columns[inside.first..inside.end]) |column| {
            assert(column.end > column.first);
            if (reduction.single) assert(column.end == column.first + 1);
        }
        assert(reduction.across <= @as(u64, width) * gray.width);
        return reduction;
    }

    fn deinit(reduction: *Reduction, work: std.mem.Allocator) void {
        assert(reduction.means.len == reduction.columns.len);
        work.free(reduction.running);
        work.free(reduction.accumulated);
        work.free(reduction.means);
        work.free(reduction.reciprocals);
        work.free(reduction.columns);
    }

    /// The samples `rows_count` pixel rows read: the picture's rows they cover, along
    /// `accumulated`, and each pixel column's samples of that, once a pixel row. Drawn
    /// smaller than its samples, the pixel rows' footprints tile the picture's rows, so
    /// each of those is read once; drawn larger, each pixel row reads the one row under
    /// its centre: either way, once for each of the more of the two.
    fn reads(reduction: *const Reduction, rows_count: u32) u64 {
        assert(rows_count > 0);
        assert(reduction.across <= @as(u64, reduction.columns.len) * reduction.gray.width);
        const rows_read = @max(rows_count, reduction.gray.height);
        return reduction.accumulated.len * rows_read + reduction.across * rows_count;
    }

    /// Each pixel column's mean over the picture's rows `rows`, each sample read once:
    /// a single row read as it is, more added up first.
    fn reduce(reduction: *Reduction, rows: Span) void {
        assert(rows.first < rows.end);
        assert(rows.end <= reduction.gray.height);
        if (rows.first == reduction.last.first and rows.end == reduction.last.end) return;
        reduction.last = rows;
        const gray = reduction.gray;
        const accumulated = reduction.accumulated;
        const count = rows.end - rows.first;
        const first_row = gray.pixels[rows.first * gray.width ..][0..gray.width];
        if (count == 1) return reduction.row_means(first_row); // Read as it is
        @memset(accumulated, 0);
        for (rows.first..rows.end) |row| {
            const line = gray.pixels[row * gray.width + reduction.from ..][0..accumulated.len];
            for (accumulated, line) |*sum, sample_gray| sum.* +%= sample_gray;
        }
        reduction.column_means(u32, accumulated, count);
    }

    /// Each pixel column's mean of its samples in `line`, `rows_count` of the picture's
    /// rows summed from column `from`, rounded: the sum times its reciprocal, shifted.
    fn column_means(
        reduction: *Reduction,
        comptime Sum: type,
        line: []const Sum,
        rows_count: u32,
    ) void {
        assert(line.len == reduction.accumulated.len);
        assert(rows_count > 0);
        const set = reduction.reciprocals_for(rows_count);
        const from = reduction.from;
        const running = reduction.running;
        running[0] = 0;
        for (running[1..], running[0 .. running.len - 1], line) |*total, before, added| {
            total.* = before +% added;
        }
        const half = @as(u64, 1) << (reciprocal_shift - 1);
        const inside = reduction.inside; // Those outside it have no mean
        const means = reduction.means[inside.first..inside.end];
        const columns = reduction.columns[inside.first..inside.end];
        const reciprocals = set[inside.first..inside.end];
        for (means, columns, reciprocals) |*value, column, reciprocal| {
            const sum = running[column.end - from] - running[column.first - from];
            value.* = @intCast((sum *% reciprocal +% half) >> reciprocal_shift);
        }
    }

    /// Each pixel column's mean of its samples in the one picture row `row`: its
    /// sample, picked, where each column covers one (`single`), else as `column_means`
    /// finds them.
    fn row_means(reduction: *Reduction, row: []const u8) void {
        assert(row.len == reduction.gray.width);
        const line = row[reduction.from..][0..reduction.accumulated.len];
        if (!reduction.single) return reduction.column_means(u8, line, 1);
        const inside = reduction.inside;
        const means = reduction.means[inside.first..inside.end];
        const columns = reduction.columns[inside.first..inside.end];
        for (means, columns) |*value, column| value.* = row[column.first];
    }

    /// Each pixel column's reciprocal of its samples in `rows_count` rows: one over the
    /// count, past the shift's fraction by its least, so a whole mean comes out whole.
    /// Made into the set not used last unless one holds them already.
    fn reciprocals_for(reduction: *Reduction, rows_count: u32) []const u64 {
        assert(rows_count > 0);
        assert(rows_count <= reduction.gray.height);
        const kept = std.mem.indexOfScalar(u32, &reduction.reciprocal_rows, rows_count);
        const set: u32 = if (kept) |index| @intCast(index) else fresh: {
            const older = 1 - reduction.reciprocal_latest; // Of two
            const one = @as(u64, 1) << reciprocal_shift;
            const columns = reduction.columns;
            const made = reduction.reciprocals[older * columns.len ..][0..columns.len];
            for (made, columns) |*reciprocal, column| {
                const count = @as(u64, column.end - column.first) * rows_count;
                reciprocal.* = if (count > 0) one / count + 1 else 0;
            }
            reduction.reciprocal_rows[older] = rows_count;
            break :fresh older;
        };
        reduction.reciprocal_latest = set;
        assert(reduction.reciprocal_rows[set] == rows_count);
        const width = reduction.columns.len;
        return reduction.reciprocals[set * width ..][0..width];
    }

    /// The mean of pixel column `index`'s samples in the rows reduced last; null for a
    /// column outside the picture.
    fn mean_at(reduction: *const Reduction, index: u32) ?u8 {
        const column = reduction.columns[index];
        if (column.end == column.first) return null;
        return reduction.means[index];
    }
};

/// The picture upright (neither turned nor slanted), as most are: each pixel the mean of
/// the samples its footprint covers (`Reduction`), its mask's alike, blended into the
/// clip, or stored as it is where it's opaque, unmasked and not a stencil inside the
/// clip's rectangle, which is what `put` gives with nothing to blend.
fn blit_upright(
    painter: *Painter,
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
    var picture: Reduction = try .init(work, gray, placed);
    defer picture.deinit(work);
    var mask: ?Reduction = if (alpha) |masking| try .init(work, masking.gray, placed) else null;
    defer if (mask) |*masking| masking.deinit(work);
    const rows_count = held.y1 - held.y0;
    var reads = picture.reads(rows_count);
    if (mask) |*masking| reads += masking.reads(rows_count);
    // The page's time spent
    if (!painter.budget.spend(div_ceil(u64, reads, samples_per_work))) return;
    var laying: Laying = .of(painter.surface, paint.fill_alpha, paint);
    const stored = laying.laid_opaque() and alpha == null and info.samples != .stencil;
    const any_x = centre(held.x0);
    for (held.y0..held.y1) |y| {
        const up = placed.inverse.apply(any_x, centre(@intCast(y)))[1];
        picture.reduce(rows_at(gray, up, placed.reach[1]) orelse continue);
        if (mask) |*masking| {
            masking.reduce(rows_at(masking.gray, up, placed.reach[1]) orelse continue);
        }
        if (stored) {
            const surface = &laying.surface;
            const from = surface.index(held.x0, @intCast(y));
            const line = surface.grays[from..][0 .. held.x1 - held.x0];
            const inside = picture.inside;
            @memcpy(line[inside.first..inside.end], picture.means[inside.first..inside.end]);
        } else {
            const reduced: Reduced = .{
                .picture = &picture,
                .mask = if (mask) |*masking| masking else null,
                .alpha = alpha,
                .x0 = held.x0,
            };
            put_row(&laying, paint, info, &reduced, @intCast(y));
        }
    }
}

/// What a pixel row of an upright picture is put from: its reduced picture, and its
/// mask's, reduced to the same row, when it has one.
const Reduced = struct {
    picture: *const Reduction,
    mask: ?*const Reduction,
    alpha: ?*const Alpha,
    /// The page column of the reductions' first.
    x0: u32,
};

/// Pixel row `y` of an upright picture, each pixel laid by `laying` as `put_sample` lays
/// it.
fn put_row(
    laying: *Laying,
    paint: *const Paint,
    info: Info,
    reduced: *const Reduced,
    y: u32,
) void {
    const held = reduced.picture.columns.len;
    assert(y < laying.surface.box.y1);
    assert((reduced.mask == null) == (reduced.alpha == null));
    const picture = reduced.picture;
    for (picture.means, picture.columns, 0..) |value, column, index| {
        if (column.end == column.first) continue; // Outside the picture
        const at: u32 = @intCast(index);
        const covering: Covering = if (reduced.alpha) |alpha| covering: {
            const masking = reduced.mask.?.mean_at(at) orelse continue; // Outside its mask
            break :covering alpha.covered(value, masking);
        } else .{ .value = value, .share = 1 };
        put_sample(laying, paint, info, .{ reduced.x0 + at, y }, covering);
    }
    assert(held == picture.means.len);
}

/// Pixel `pixel`'s centre, where it's sampled.
fn centre(pixel: u32) f32 {
    return @as(f32, @floatFromInt(pixel)) + 0.5;
}

/// Samples along a side of a picture, from `first` to before `end`.
const Span = struct { first: u32, end: u32 };

/// The picture's columns a pixel's footprint covers, its centre at `across` its unit
/// square and reaching `reach` of it either side; null outside it.
fn columns_at(gray: Gray, across: f32, reach: f32) ?Span {
    assert(gray.width > 0);
    if (!(across >= 0 and across < 1)) return null;
    const width: f32 = @floatFromInt(gray.width);
    return span_at(gray.width, across * width, reach * width);
}

/// The picture's rows a pixel's footprint covers, its centre at `up` its unit square,
/// the picture's first row at the top; null outside it.
fn rows_at(gray: Gray, up: f32, reach: f32) ?Span {
    assert(gray.height > 0);
    if (!(up >= 0 and up < 1)) return null;
    const height: f32 = @floatFromInt(gray.height);
    return span_at(gray.height, (1 - up) * height, reach * height);
}

/// The samples of a side `count` long whose centres fall within `half` samples of
/// `position`, where a pixel's centre falls: those a pixel's footprint covers. The one
/// `position` falls in when none do, as for a picture drawn larger than its samples,
/// whose pixels each take the sample under their centre.
fn span_at(count: u32, position: f32, half: f32) Span {
    assert(count > 0);
    assert(position >= 0);
    const under = @min(count - 1, @as(u32, @intFromFloat(position)));
    // A sample's centre is half a sample past its start
    const low = @floor(position - half - 0.5) + 1;
    const high = @floor(position + half - 0.5);
    if (!(high >= low)) return .{ .first = under, .end = under + 1 };
    const last: f32 = @floatFromInt(count - 1);
    const first: u32 = @intFromFloat(std.math.clamp(low, 0, last));
    const end: u32 = @as(u32, @intFromFloat(std.math.clamp(high, 0, last))) + 1;
    assert(first < end);
    assert(end <= count);
    return .{ .first = first, .end = end };
}

/// The most samples a pixel's footprint reaching `reach` of the unit square covers on
/// `gray`: what each pixel's mean may read.
fn footprint_samples(gray: Gray, reach: [2]f32) u64 {
    assert(gray.width > 0);
    assert(gray.height > 0);
    return side_samples(gray.width, reach[0]) * side_samples(gray.height, reach[1]);
}

/// The most samples of a side `count` long a footprint reaching `reach` of it covers.
fn side_samples(count: u32, reach: f32) u64 {
    assert(count > 0);
    const most: f32 = @floatFromInt(count);
    const covered = @floor(2 * reach * most) + 1; // Each sample's centre a sample apart
    return @intFromFloat(std.math.clamp(covered, 1, most));
}

/// The mean of `gray`'s samples in `columns` and `rows`, rounded to a gray: what a pixel
/// covering them shows.
fn mean(gray: Gray, columns: Span, rows: Span) u8 {
    assert(columns.first < columns.end);
    assert(rows.first < rows.end);
    var sum: u64 = 0;
    for (rows.first..rows.end) |row| {
        const row_samples = gray.pixels[row * gray.width ..][columns.first..columns.end];
        for (row_samples) |sample_gray| sum += sample_gray;
    }
    const count = @as(u64, columns.end - columns.first) * (rows.end - rows.first);
    return @intFromFloat(@round(@as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(count))));
}

/// One sample laid by `laying` at `pixel`, the share of it its mask gives covering
/// what's below: a stencil paints `paint`'s fill colour where it's 0.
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
    // A stencil's gray is the share of the pixel it paints: whole where it's 0, none
    // where 255, and between, where a pixel covers some of each
    const painted: f32 = if (stencil) stencil_share(value) else 1;
    const covered = covering.share * painted;
    if (!(covered > 0)) return; // Nothing of it here, whatever the clip
    // Nothing of it shows outside the clip: a shading's gray there not worked out
    if (!(paint.clip.coverage(x, y) > 0)) return;
    // A stencil painted in the fill, a shading's gray there or none
    const ink = if (stencil) paint.fill.at(x, y) orelse return else value;
    laying.put(x, y, covered, ink);
}

/// The share of a pixel a stencil's gray `value` paints: 0 paints it whole.
fn stencil_share(value: u8) f32 {
    const most: f32 = std.math.maxInt(u8);
    return (most - @as(f32, @floatFromInt(value))) / most;
}

/// A painter on `page` for a test that draws no shape: no raster.
fn test_painter(page: Page, work: std.mem.Allocator, budget: *raster.Budget) !Painter {
    assert(page.width > 0);
    const rooms = try work.create(painter_mod.Rooms);
    rooms.* = try .init(work);
    const masks = try work.create(painter_mod.Masks);
    masks.* = .{};
    return .init(page, undefined, rooms, masks, work, budget);
}

test "an upright picture's samples land as the general path puts them, flipped or not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const size = 40;
    // A 7 by 5 picture, every sample its own gray, drawn at sizes that don't divide
    var pixels: [35]u8 = undefined;
    for (&pixels, 0..) |*pixel, index| pixel.* = @intCast(index * 7);
    const gray: Gray = .{ .pixels = &pixels, .width = 7, .height = 5 };
    const info: Info = .{
        .width = 7,
        .height = 5,
        .samples = .{ .colour = .{ .space = .gray, .bits = 8, .named = true } },
        .inverted = false,
    };
    // A clip of the whole page as a shape: the general path, each sample blended in whole
    const whole = try alloc.alloc(u8, size * size);
    @memset(whole, 255);
    const mask: painter_mod.Mask = .{ .bytes = whole, .x0 = 0, .y0 = 0, .width = size };
    const placements = [_]Matrix{
        .{ .a = 23.3, .d = 17.9, .e = 3.25, .f = 5.5 },
        .{ .a = -23.3, .d = 17.9, .e = 31.5, .f = 2.75 }, // Flipped left to right
        .{ .a = 13.1, .d = -29.7, .e = 1.1, .f = 33.3 }, // Flipped top to bottom
        .{ .a = 60, .d = 60, .e = -9.5, .f = -11.25 }, // Past the page's edges
        .{ .a = 3.3, .d = 2.1, .e = 4.5, .f = 6.25 }, // Smaller than its samples
    };
    for (placements) |placement| {
        var drawn: [2][size * size]u8 = undefined;
        for (&drawn, [2]?painter_mod.Mask{ null, mask }) |*buffer, clip_mask| {
            @memset(buffer, 0x80);
            const page: Page = .{ .buf = buffer, .width = size, .height = size, .stride = size };
            var budget: raster.Budget = .{ .left = page_work.page_work_max };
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
    // A stroke a sample wide down an 8 by 8 stencil drawn on 2 by 2 pixels: once each
    // pixel took the sample at its centre, and the stroke between them was lost
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var pixels: [64]u8 = @splat(255);
    for (0..8) |row| pixels[row * 8 + 1] = 0; // Painted where 0
    const gray: Gray = .{ .pixels = &pixels, .width = 8, .height = 8 };
    const info: Info = .{ .width = 8, .height = 8, .samples = .stencil, .inverted = false };
    var buffer: [4]u8 = @splat(255);
    const page: Page = .{ .buf = &buffer, .width = 2, .height = 2, .stride = 2 };
    var budget: raster.Budget = .{ .left = page_work.page_work_max };
    var painter = try test_painter(page, alloc, &budget);
    const clip: painter_mod.Clip = .{ .x0 = 0, .y0 = 0, .x1 = 2, .y1 = 2, .mask = null };
    const paint: Paint = .{ .clip = clip, .fill = .{ .gray = 0 } };
    try blit(&painter, .{ .a = 2, .d = 2 }, &paint, info, gray, null);
    // A quarter of each left pixel's samples painted black, none of the right ones'
    const quarter: u8 = @intFromFloat(@round(255.0 * 3.0 / 4.0));
    try std.testing.expectEqualSlices(u8, &.{ quarter, 255, quarter, 255 }, &buffer);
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
        const width = byte_values; // Every value at least once, for one component
        const height = 3;
        const bytes = try alloc.alloc(u8, width * height * per);
        prng.random().bytes(bytes);
        for (bytes[0..byte_values], 0..) |*byte, value| byte.* = @intCast(value);
        const info: Info = .{
            .width = width,
            .height = height,
            .samples = .{ .colour = .{ .space = space, .bits = 8, .named = true } },
            .inverted = false,
        };
        var budget: raster.Budget = .{ .left = page_work.page_work_max };
        var painter = try test_painter(page, alloc, &budget);
        const fast = (try samples(&painter, info, bytes)).?;
        const general = try alloc.alloc(u8, width * height);
        const whole: Unpacking = .{ .step = 1, .width = width, .height = height };
        any_samples(general, info, whole, width * per, bytes);
        try std.testing.expectEqualSlices(u8, general, fast.pixels);
    }
}

test "a picture of more samples than a page's grays is sampled down, never failing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Once, a picture of 8000 by 8000 bits was made 64 MB of grays: past a page's
    // memory, the page failed, its text after the picture lost
    const side = 8000;
    const row_bytes = side / 8;
    const bytes = try alloc.alloc(u8, row_bytes * side);
    @memset(bytes, 0x0f); // Each row four black samples, four white, in turn
    const info: Info = .{
        .width = side,
        .height = side,
        .samples = .{ .colour = .{ .space = .gray, .bits = 1, .named = true } },
        .inverted = false,
    };
    var page_pixels: [1]u8 = undefined;
    const page: Page = .{ .buf = &page_pixels, .width = 1, .height = 1, .stride = 1 };
    var budget: raster.Budget = .{ .left = page_work.page_work_max };
    var painter = try test_painter(page, alloc, &budget);
    const gray = (try samples(&painter, info, bytes)).?;
    try std.testing.expect(gray.pixels.len <= grays_max);
    try std.testing.expect(gray.width < side);
    const unpacking: Unpacking = .of(info, grays_max);
    try std.testing.expectEqual(unpacking.width, gray.width);
    // Every `step`th sample: a black one where its column falls in a black four
    for (0..gray.width) |column| {
        const black = (column * unpacking.step) % 8 < 4;
        try std.testing.expectEqual(black, gray.pixels[column] == 0);
    }
}

test "a CCITT picture's grays are the means of its squares, a sample a gray when it may" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // 155 by 29 samples of text, G4, and its rows as a PBM keeps them, black 1
    const pbm = @embedFile("../pdf/testdata/ccitt/text.pbm");
    const width = 155;
    const height = 29;
    const row_bytes = (width + 7) / 8;
    const rows = pbm[pbm.len - row_bytes * height ..];
    const entries = [_]pdf_object.Entry{
        .{ .key = "K", .value = .{ .integer = -1 } },
        .{ .key = "Columns", .value = .{ .integer = width } },
    };
    const unpacked: pdf_document.Decoded = .{
        .bytes = @embedFile("../pdf/testdata/ccitt/text.g4"),
        .undecoded = .ccitt,
        .codec_params = .{ .dict = .{ .entries = &entries } },
    };
    const info: Info = .{
        .width = width,
        .height = height,
        .samples = .{ .colour = .{ .space = .gray, .bits = 1, .named = true } },
        .inverted = false,
    };
    var page_pixels: [1]u8 = undefined;
    const page: Page = .{ .buf = &page_pixels, .width = 1, .height = 1, .stride = 1 };
    // As many grays as samples, then fewer: squares of 1, 2 and 3 samples a side
    for ([_]u64{ width * height, 1200, 600 }, [_]u32{ 1, 2, 3 }) |wanted, step| {
        var budget: raster.Budget = .{ .left = page_work.page_work_max };
        var painter = try test_painter(page, alloc, &budget);
        const asked: Asked = .{ .wanted = wanted, .part = .picture };
        const gray = (try ccitt_gray(&painter, info, unpacked, asked)).?;
        try std.testing.expectEqual(div_ceil(u32, width, step), gray.width);
        try std.testing.expectEqual(div_ceil(u32, height, step), gray.height);
        for (0..gray.height) |square_y| {
            for (0..gray.width) |square_x| {
                var black: u64 = 0;
                var count: u64 = 0;
                for (square_y * step..@min(height, (square_y + 1) * step)) |y| {
                    for (square_x * step..@min(width, (square_x + 1) * step)) |x| {
                        black += rows[y * row_bytes + x / 8] >> @intCast(7 - x % 8) & 1;
                        count += 1;
                    }
                }
                // Black a 0 sample (/BlackIs1 false), a 0 sample of DeviceGray black
                const ink: Ink = .{ .white = 255, .black = 0 };
                const drawn = gray.pixels[square_y * gray.width + square_x];
                try std.testing.expectEqual(ink.mean(black, count), drawn);
            }
        }
    }
}

test "a JBIG2 picture's grays are the means of its page's squares, black a JBIG2 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A page of 300 by 160 samples jbig2enc coded as a generic region, and its rows as a
    // PBM keeps them, black 1
    const pbm = @embedFile("../pdf/testdata/jbig2/blocks.pbm");
    const width = 300;
    const height = 160;
    const row_bytes = (width + 7) / 8;
    const rows = pbm[pbm.len - row_bytes * height ..];
    const unpacked: pdf_document.Decoded = .{
        .bytes = @embedFile("../pdf/testdata/jbig2/blocks.generic"),
        .undecoded = .jbig2,
        .codec_params = null,
    };
    const info: Info = .{
        .width = width,
        .height = height,
        .samples = .{ .colour = .{ .space = .gray, .bits = 1, .named = true } },
        .inverted = false,
    };
    var page_pixels: [1]u8 = undefined;
    const page: Page = .{ .buf = &page_pixels, .width = 1, .height = 1, .stride = 1 };
    var doc: Document = undefined; // Its globals aren't asked for: it names none
    // As many grays as samples, then fewer: squares of 1, 2 and 3 samples a side
    for ([_]u64{ width * height, 12_000, 6_000 }, [_]u32{ 1, 2, 3 }) |wanted, step| {
        var budget: raster.Budget = .{ .left = page_work.page_work_max };
        var painter = try test_painter(page, alloc, &budget);
        const asked: Asked = .{ .wanted = wanted, .part = .picture };
        const gray = (try jbig2_gray(&painter, &doc, info, unpacked, asked)).?;
        try std.testing.expectEqual(div_ceil(u32, width, step), gray.width);
        try std.testing.expectEqual(div_ceil(u32, height, step), gray.height);
        try std.testing.expect(budget.left < page_work.page_work_max); // Its work taken
        for (0..gray.height) |square_y| {
            for (0..gray.width) |square_x| {
                var black: u64 = 0;
                var count: u64 = 0;
                for (square_y * step..@min(height, (square_y + 1) * step)) |y| {
                    for (square_x * step..@min(width, (square_x + 1) * step)) |x| {
                        black += rows[y * row_bytes + x / 8] >> @intCast(7 - x % 8) & 1;
                        count += 1;
                    }
                }
                // Black a 0 sample, a 0 sample of DeviceGray black
                const ink: Ink = .{ .white = 255, .black = 0 };
                const drawn = gray.pixels[square_y * gray.width + square_x];
                try std.testing.expectEqual(ink.mean(black, count), drawn);
            }
        }
    }
    // Past the page's budget: passed over, never drawn in part
    var spent: raster.Budget = .{ .left = 1000 };
    var painter = try test_painter(page, alloc, &spent);
    const asked: Asked = .{ .wanted = width * height, .part = .picture };
    try std.testing.expect(try jbig2_gray(&painter, &doc, info, unpacked, asked) == null);
}

test "a bilevel row's changing elements, found a byte or a change at a time" {
    var prng = std.Random.DefaultPrng.init(0x6a62);
    const random = prng.random();
    var row: [9]u8 = undefined;
    var found: [72]u32 = undefined;
    var expected: [72]u32 = undefined;
    for (0..500) |_| {
        // Runs of any length, the bits past the width 0 as a decoded page keeps them
        const width = random.intRangeAtMost(u32, 1, 72);
        var colour: u8 = 0;
        for (&row) |*byte| {
            if (random.boolean()) colour = ~colour;
            byte.* = if (random.uintLessThan(u8, 4) == 0) random.int(u8) else colour;
        }
        for (0..row.len * 8) |x| {
            if (x >= width) row[x / 8] &= ~(@as(u8, 0x80) >> @intCast(x % 8));
        }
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

test "a CCITT picture's ink is its samples' as the picture reads them, black as /BlackIs1 says" {
    const gray: Info = .{
        .width = 1,
        .height = 1,
        .samples = .{ .colour = .{ .space = .gray, .bits = 8, .named = true } },
        .inverted = false,
    };
    try std.testing.expectEqual(Ink{ .white = 255, .black = 0 }, ink_of(gray, false).?);
    try std.testing.expectEqual(Ink{ .white = 0, .black = 255 }, ink_of(gray, true).?);
    var turned = gray;
    turned.inverted = true; // /Decode [1 0]
    try std.testing.expectEqual(Ink{ .white = 0, .black = 255 }, ink_of(turned, false).?);
    // A stencil paints where its sample is 0: a black pixel, unless /BlackIs1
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
        // One pixel: every component its least, then turned round, its most
        const bytes = try alloc.alloc(u8, per);
        @memset(bytes, 0);
        const most = try alloc.alloc(u8, per);
        @memset(most, std.math.maxInt(u8));
        const info: Info = .{
            .width = 1,
            .height = 1,
            .samples = .{ .colour = .{ .space = space, .bits = 8, .named = true } },
            .inverted = true,
        };
        const one: Unpacking = .{ .step = 1, .width = 1, .height = 1 };
        var turned: [1]u8 = undefined;
        any_samples(&turned, info, one, per, bytes);
        var plain_info = info;
        plain_info.inverted = false;
        var plain: [1]u8 = undefined;
        any_samples(&plain, plain_info, one, per, most);
        try std.testing.expectEqual(plain[0], turned[0]);
    }
}
