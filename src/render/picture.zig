//! A page's pictures (ISO 32000-1, 8.9): image XObjects and inline images, their
//! samples as grays (any depth, any colour space, through `/Decode`), a JPEG through
//! noface's own decoder, a stencil mask as the fill colour where it's set. Each is drawn
//! through the transform that maps its unit square onto the page, sampled at each
//! pixel's centre, inside the clip. JPX, CCITT and JBIG2 come later; until then they're
//! passed over.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const pdf_content = @import("../pdf/content.zig");
const pdf_object = @import("../pdf/object.zig");
const image = @import("../gfx/image.zig");
const image_pixels_max = @import("../gfx/decoded.zig").pixels_max;
const color = @import("color.zig");
const page_mod = @import("page.zig");
const raster = @import("raster.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;
const Matrix = page_mod.Matrix;

/// The most samples a picture may have: past a page's worth at the highest resolution
/// a scan uses, a bound on the memory it takes.
const samples_max = 64 << 20;

const Gray = struct { pixels: []const u8, width: u32, height: u32 };
/// A JPEG is decoded to at most this many times the pixels it's drawn on: twice its
/// drawn width and height, so sampling it down stays smooth, never more than it shows.
const decoded_per_drawn = 4;

/// Draws the image XObject `Do` names; false when it names something else (a form).
pub fn draw_named(
    pt: *page_mod.Painter,
    gs: anytype,
    resources: Dict,
    op: pdf_content.Op,
) page_mod.Error!bool {
    assert(std.mem.eql(u8, op.name, "Do"));
    if (op.operands.len != 1) return false;
    const doc = pt.doc;
    const xobjects = try doc.dict_of(resources.get("XObject")) orelse return false;
    const ref = xobjects.get(op.operands[0].as_name() orelse return false) orelse return false;
    if (ref != .ref) return false;
    const s = try doc.stream(ref.ref) orelse return false;
    const subtype = (s.dict.get("Subtype") orelse return false).as_name() orelse return false;
    if (!std.mem.eql(u8, subtype, "Image")) return false;
    const info = try Info.of(doc, s.dict, resources);
    const d = doc.decoded(s, samples_max) catch return true; // Unreadable: nothing drawn
    try draw(pt, gs, info, d);
    return true;
}

/// Draws an inline picture, its data already decrypted with the content stream.
// Assertions: it only reads the file's own picture; Info.of and draw check what's ours.
pub fn draw_inline(
    pt: *page_mod.Painter,
    gs: anytype,
    resources: Dict,
    img: pdf_content.Inline,
) page_mod.Error!void {
    const info = try Info.of(pt.doc, img.dict, resources);
    const d = pt.doc.unfiltered(img.dict, img.data, samples_max) catch return;
    try draw(pt, gs, info, d);
}

/// What the dictionary says of the samples, full keys or an inline picture's short ones.
const Info = struct {
    width: u32,
    height: u32,
    bits: u32,
    space: color.Space,
    mask: bool, // A stencil: painted in the fill colour where a sample is 0
    inverted: bool, // `/Decode [1 0]`: the samples read the other way

    fn of(doc: *Document, d: Dict, resources: Dict) page_mod.Error!Info {
        const w = (try doc.deref(entry_of(d, "Width", "W"))).number() orelse 0;
        const h = (try doc.deref(entry_of(d, "Height", "H"))).number() orelse 0;
        const mask = (try doc.deref(entry_of(d, "ImageMask", "IM")));
        const is_mask = mask == .boolean and mask.boolean;
        const bits = (try doc.deref(entry_of(d, "BitsPerComponent", "BPC"))).number() orelse 8;
        const cs = try doc.deref(entry_of(d, "ColorSpace", "CS"));
        const space: color.Space = if (cs == .name)
            try color.named(doc, resources, inline_space(cs))
        else
            try color.space_of(doc, cs);
        const decode = try doc.deref(entry_of(d, "Decode", "D"));
        const inverted = decode == .array and decode.array.len >= 2 and
            (decode.array[0].number() orelse 0) > (decode.array[1].number() orelse 1);
        const info: Info = .{
            .width = if (w >= 1 and w <= samples_max) @intFromFloat(w) else 0,
            .height = if (h >= 1 and h <= samples_max) @intFromFloat(h) else 0,
            .bits = if (is_mask) 1 else if (bits >= 1 and bits <= 16) @intFromFloat(bits) else 8,
            .space = if (is_mask) .gray else space,
            .mask = is_mask,
            .inverted = inverted,
        };
        assert(info.bits >= 1);
        assert(info.bits <= 16);
        assert(info.width <= samples_max);
        assert(info.height <= samples_max);
        if (info.mask) assert(info.space == .gray);
        return info;
    }
};

fn entry_of(d: Dict, long: []const u8, short: []const u8) Object {
    return d.get(long) orelse d.get(short) orelse .null;
}

/// An inline picture's abbreviated colour space names, as their full ones.
fn inline_space(o: Object) Object {
    const n = o.name;
    if (std.mem.eql(u8, n, "G")) return .{ .name = "DeviceGray" };
    if (std.mem.eql(u8, n, "RGB")) return .{ .name = "DeviceRGB" };
    if (std.mem.eql(u8, n, "CMYK")) return .{ .name = "DeviceCMYK" };
    return o;
}

fn draw(
    pt: *page_mod.Painter,
    gs: anytype,
    info: Info,
    d: pdf_document.Decoded,
) page_mod.Error!void {
    assert(info.bits >= 1);
    assert(info.bits <= 16);
    if (info.width == 0 or info.height == 0) return;
    if (@as(u64, info.width) * info.height > samples_max) return;
    const gray: Gray = if (d.undecoded) |f| switch (f) {
        .dct => jpeg(pt.alloc, d.bytes, drawn_pixels(gs.ctm)) orelse return,
        else => return, // JPX, CCITT and JBIG2: not drawn yet
    } else try samples(pt.alloc, info, d.bytes) orelse return;
    assert(gray.pixels.len == @as(u64, gray.width) * gray.height);
    blit(pt, gs, info, gray);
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

/// The JPEG in `bytes`, decoded no bigger than it needs for `drawn` pixels: shrunk by
/// its DCT when it's drawn small, as a page measured for its margins is.
fn jpeg(alloc: std.mem.Allocator, bytes: []const u8, drawn: u64) ?Gray {
    assert(drawn > 0);
    const most = @min(image_pixels_max, drawn * decoded_per_drawn);
    const g = image.decode_gray_from(alloc, .{ .bytes = bytes }, most) orelse return null;
    assert(g.pixels.len == @as(u64, g.width) * g.height);
    return .{ .pixels = g.pixels, .width = g.width, .height = g.height };
}

/// The raw samples as one gray a pixel: each pixel's components read at their depth
/// and made a gray by the picture's colour space.
fn samples(alloc: std.mem.Allocator, info: Info, bytes: []const u8) page_mod.Error!?Gray {
    assert(info.width > 0);
    assert(info.height > 0);
    const per = info.space.components();
    const row_bits = @as(u64, info.width) * per * info.bits;
    const row_bytes: u64 = (row_bits + 7) / 8;
    if (row_bytes * info.height > bytes.len) return null; // Short data: not drawn
    const out = try alloc.alloc(u8, info.width * info.height);
    const max_value: f64 = @floatFromInt((@as(u32, 1) << @intCast(@min(info.bits, 16))) - 1);
    var comps: [4]Object = undefined;
    for (0..info.height) |y| {
        const row = bytes[@intCast(y * row_bytes)..][0..@intCast(row_bytes)];
        for (0..info.width) |x| {
            for (0..@min(per, 4)) |k| {
                const v = sample(row, (x * per + k) * info.bits, info.bits);
                var unit = @as(f64, @floatFromInt(v)) / max_value;
                if (info.inverted) unit = 1 - unit;
                comps[k] = if (info.space == .indexed) .{ .integer = v } else .{ .real = unit };
            }
            out[y * info.width + x] = if (info.mask)
                (if (comps[0].real == 0) 0 else 255)
            else
                color.of(info.space, comps[0..@min(per, 4)]);
        }
    }
    assert(out.len == @as(u64, info.width) * info.height);
    return .{ .pixels = out, .width = info.width, .height = info.height };
}

/// The `bits`-wide sample starting at bit `at` of `row`, high bits first.
fn sample(row: []const u8, at: u64, bits: u32) u32 {
    assert(bits >= 1);
    assert(bits <= 16);
    assert(at + bits <= @as(u64, row.len) * 8);
    if (bits == 8) return row[@intCast(at / 8)];
    if (bits == 16) return @as(u32, row[@intCast(at / 8)]) << 8 | row[@intCast(at / 8 + 1)];
    var v: u32 = 0;
    for (0..bits) |i| {
        const bit = at + i;
        v = v << 1 | (row[@intCast(bit / 8)] >> @intCast(7 - bit % 8) & 1);
    }
    return v;
}

/// The picture drawn through the transform: its unit square's corners bound the pixels
/// it may touch, and each of those is sampled through the inverse.
fn blit(pt: *page_mod.Painter, gs: anytype, info: Info, g: Gray) void {
    assert(g.width > 0);
    assert(g.height > 0);
    assert(g.pixels.len == @as(u64, g.width) * g.height);
    const m = gs.ctm;
    const det = m.a * m.d - m.b * m.c;
    if (!(@abs(det) > 1e-9)) return; // Squashed to nothing: nothing to draw
    const inv = m.inverted().?; // Not flat, as just checked
    const inf = std.math.inf(f32);
    var box = [4]f32{ inf, inf, -inf, -inf };
    for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |c| {
        const p = m.apply(c[0], c[1]);
        box = .{
            @min(box[0], p[0]), @min(box[1], p[1]),
            @max(box[2], p[0]), @max(box[3], p[1]),
        };
    }
    const clip = gs.clip;
    const width: f32 = @floatFromInt(g.width);
    const height: f32 = @floatFromInt(g.height);
    const x0 = @max(clip.x0, edge(box[0]));
    const y0 = @max(clip.y0, edge(box[1]));
    const x1 = @min(clip.x1, edge(box[2]) + 1);
    const y1 = @min(clip.y1, edge(box[3]) + 1);
    if (x0 >= x1 or y0 >= y1) return;
    for (y0..y1) |y| {
        for (x0..x1) |x| {
            const centre_x = @as(f32, @floatFromInt(x)) + 0.5;
            const centre_y = @as(f32, @floatFromInt(y)) + 0.5;
            const uv = inv.apply(centre_x, centre_y);
            if (!(uv[0] >= 0 and uv[0] < 1 and uv[1] >= 0 and uv[1] < 1)) continue;
            const col: u32 = @min(g.width - 1, @as(u32, @intFromFloat(uv[0] * width)));
            const row: u32 = @min(g.height - 1, @as(u32, @intFromFloat((1 - uv[1]) * height)));
            const v = g.pixels[row * g.width + col];
            put(pt, gs, info, @intCast(x), @intCast(y), v);
        }
    }
}

/// One sample onto the page: a stencil paints the fill colour where it's 0.
fn put(pt: *page_mod.Painter, gs: anytype, info: Info, x: u32, y: u32, v: u8) void {
    assert(x < pt.page.width);
    assert(y < pt.page.height);
    const a = gs.fill_alpha * gs.clip.coverage(x, y);
    if (!(a > 0)) return;
    assert(a <= 1); // Each share at most 1, as is their product
    if (info.mask and v != 0) return;
    const gray: f32 = @floatFromInt(if (info.mask) gs.fill else v);
    const at = y * pt.page.stride + x;
    const dst: f32 = @floatFromInt(pt.page.buf[at]);
    // Between the two grays, so not below 0
    pt.page.buf[at] = @intCast(raster.round_whole(dst + (gray - dst) * a));
}

/// A device coordinate as the pixel it falls in, kept on the page.
fn edge(v: f32) u32 {
    if (!(v > 0)) return 0;
    if (v > 1 << 20) return 1 << 20;
    return @intFromFloat(@floor(v));
}
