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
const Page = @import("../gfx/page.zig").Page;
const image_pixels_max = @import("../gfx/decoded.zig").pixels_max;
const color = @import("color.zig");
const painter_mod = @import("painter.zig");
const xref = @import("../pdf/xref.zig");
const raster = @import("raster.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;
const Matrix = @import("../pdf/matrix.zig").Matrix;
const Painter = painter_mod.Painter;
const Paint = painter_mod.Paint;
const Error = pdf_document.Error;

/// The most samples a picture may have: past a page's worth at the highest resolution
/// a scan uses, a bound on the memory it takes.
const samples_max = 64 << 20;

const Gray = struct { pixels: []const u8, width: u32, height: u32 };
/// A JPEG is decoded to at most this many times the pixels it's drawn on: twice its
/// drawn width and height, so sampling it down stays smooth, never more than it shows.
const decoded_per_drawn = 4;
/// The values a byte sample may take.
const byte_values = std.math.maxInt(u8) + 1;

/// Draws the picture `Do` named, its stream `s`, through `ctm` in `paint`'s clip;
/// what it reads, read into the painter's work memory. One whose data can't be read,
/// or doesn't fit the page's memory once unpacked, is passed over and the rest of the
/// page drawn, as the JPEG decoder draws a picture too large for its memory smaller.
pub fn draw_image(
    painter: *Painter,
    doc: *Document,
    ctm: Matrix,
    paint: *const Paint,
    resources: Dict,
    s: xref.Stream,
) Error!void {
    assert(s.dict.get("Subtype") != null); // An image, as the walk read it
    const info = try Info.of(doc, painter.work, s.dict, resources);
    // Unreadable, or too large to unpack: passed over
    const d = doc.decoded(painter.work, s, samples_max) catch return;
    assert(d.bytes.len <= @max(samples_max, s.data.len));
    try draw(painter, ctm, paint, info, d);
}

/// Draws an inline picture, its data already decrypted with the content stream.
// Assertions: it only reads the file's own picture; Info.of and draw check what's ours.
pub fn draw_inline(
    painter: *Painter,
    doc: *Document,
    ctm: Matrix,
    paint: *const Paint,
    resources: Dict,
    img: pdf_content.Inline,
) Error!void {
    const info = try Info.of(doc, painter.work, img.dict, resources);
    // Unreadable, or too large to unpack: passed over, as `draw_image` passes one over
    const d = doc.unfiltered(painter.work, img.dict, img.data, samples_max) catch return;
    try draw(painter, ctm, paint, info, d);
}

/// What a picture's samples are (8.9.5 and 8.9.6.2): a stencil mask's, or colours'.
const Samples = union(enum) {
    /// A stencil mask: a bit a sample, painted in the fill colour where it's 0.
    stencil,
    colour: Colour,
};

/// Colour samples: each pixel's components in `space`, `bits` deep each.
const Colour = struct { space: color.Space, bits: u32 };

/// The most bits a sample may have (8.9.5.1).
const bits_max = 16;

/// What the dictionary says of the samples, full keys or an inline picture's short ones.
const Info = struct {
    width: u32,
    height: u32,
    samples: Samples,
    inverted: bool, // `/Decode [1 0]`: the samples read the other way

    fn of(doc: *Document, work: std.mem.Allocator, d: Dict, resources: Dict) Error!Info {
        const w = (try doc.deref(entry_of(d, "Width", "W"))).number() orelse 0;
        const h = (try doc.deref(entry_of(d, "Height", "H"))).number() orelse 0;
        const mask = (try doc.deref(entry_of(d, "ImageMask", "IM")));
        const decode = try doc.deref(entry_of(d, "Decode", "D"));
        const inverted = decode == .array and decode.array.len >= 2 and
            (decode.array[0].number() orelse 0) > (decode.array[1].number() orelse 1);
        const stencil = mask == .boolean and mask.boolean;
        const read: Samples = if (stencil)
            .stencil
        else
            .{ .colour = try colour_of(doc, work, d, resources) };
        const info: Info = .{
            .width = if (w >= 1 and w <= samples_max) @intFromFloat(w) else 0,
            .height = if (h >= 1 and h <= samples_max) @intFromFloat(h) else 0,
            .samples = read,
            .inverted = inverted,
        };
        assert(info.width <= samples_max);
        assert(info.height <= samples_max);
        return info;
    }

    /// Bits a component: a stencil's one.
    fn bits(info: Info) u32 {
        const b = switch (info.samples) {
            .stencil => 1,
            .colour => |c| c.bits,
        };
        assert(b >= 1);
        assert(b <= bits_max);
        return b;
    }

    /// Components a pixel: a stencil's one.
    fn components(info: Info) u32 {
        return switch (info.samples) {
            .stencil => 1,
            .colour => |c| c.space.components(),
        };
    }
};

/// A colour picture's space and depth, as its dictionary gives them.
fn colour_of(
    doc: *Document,
    work: std.mem.Allocator,
    d: Dict,
    resources: Dict,
) Error!Colour {
    const bits = (try doc.deref(entry_of(d, "BitsPerComponent", "BPC"))).number() orelse 8;
    const cs = try doc.deref(entry_of(d, "ColorSpace", "CS"));
    const space: color.Space = if (cs == .name)
        try color.named(doc, work, resources, inline_space(cs))
    else
        try color.space_of(doc, work, cs);
    const c: Colour = .{
        .space = space,
        .bits = if (bits >= 1 and bits <= bits_max) @intFromFloat(bits) else 8,
    };
    assert(c.bits >= 1);
    assert(c.bits <= bits_max);
    return c;
}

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
    painter: *Painter,
    ctm: Matrix,
    paint: *const Paint,
    info: Info,
    d: pdf_document.Decoded,
) Error!void {
    assert(info.bits() >= 1);
    assert(info.components() >= 1);
    if (info.width == 0 or info.height == 0) return;
    if (@as(u64, info.width) * info.height > samples_max) return;
    const gray: Gray = if (d.undecoded) |codec| switch (codec) {
        .dct => jpeg(painter.work, info, d.bytes, drawn_pixels(ctm)) orelse return,
        .jpx, .ccitt, .jbig2 => return, // Not drawn yet
    } else try samples(painter.work, info, d.bytes) orelse return;
    assert(gray.pixels.len == @as(u64, gray.width) * gray.height);
    try blit(painter, ctm, paint, info, gray);
}

/// A decoder's gray read as the dictionary says of the samples, as `any_samples`
/// reads raw ones: a stencil painted (0) where its sample is black, or white under
/// `/Decode [1 0]`, else left (255); a colour picture's gray turned round under
/// `/Decode [1 0]`, but for four components, whose inks the JPEG decoder reads the
/// other way round already, as Adobe stores them and as such a `/Decode` says.
fn read_as_samples(info: Info, pixels: []u8) void {
    assert(pixels.len > 0);
    assert(info.width > 0);
    const half = byte_values / 2;
    switch (info.samples) {
        .stencil => for (pixels) |*p| {
            const zero = if (info.inverted) p.* >= half else p.* < half;
            p.* = if (zero) 0 else std.math.maxInt(u8);
        },
        .colour => |c| if (info.inverted and c.space.components() != cmyk_components) {
            for (pixels) |*p| p.* = std.math.maxInt(u8) - p.*;
        },
    }
}

/// A CMYK colour's components.
const cmyk_components = 4;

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
/// its DCT when it's drawn small, as a page measured for its margins is. Its gray read
/// as `info` says of its samples.
fn jpeg(alloc: std.mem.Allocator, info: Info, bytes: []const u8, drawn: u64) ?Gray {
    assert(drawn > 0);
    const most = @min(image_pixels_max, drawn * decoded_per_drawn);
    const g = image.decode_gray_from(alloc, .{ .bytes = bytes }, most) orelse return null;
    assert(g.pixels.len == @as(u64, g.width) * g.height);
    read_as_samples(info, g.pixels);
    return .{ .pixels = g.pixels, .width = g.width, .height = g.height };
}

/// The raw samples as one gray a pixel: each pixel's components read at their depth
/// and made a gray by the picture's colour space. Byte samples of gray, an index or
/// RGB, read as they are (no `/Decode` turning them round), are the most common by far,
/// and are read a byte at a time through tables instead.
fn samples(alloc: std.mem.Allocator, info: Info, bytes: []const u8) Error!?Gray {
    assert(info.width > 0);
    assert(info.height > 0);
    const per = info.components();
    const row_bits = @as(u64, info.width) * per * info.bits();
    const row_bytes: u64 = (row_bits + 7) / 8;
    if (row_bytes * info.height > bytes.len) return null; // Short data: not drawn
    const out = try alloc.alloc(u8, info.width * info.height);
    const count = out.len * per;
    const space = switch (info.samples) {
        .stencil => return any_samples_gray(out, info, row_bytes, bytes),
        .colour => |c| c.space,
    };
    const bytewise = info.bits() == 8 and !info.inverted;
    if (!bytewise) {
        any_samples(out, info, row_bytes, bytes);
    } else switch (space) {
        .gray => through_table(out, bytes[0..count], &gray_table()),
        .indexed => |t| through_table(out, bytes[0..count], t),
        .rgb => rgb_bytes(out, bytes[0..count]),
        .cmyk, .lab, .tint, .pattern => any_samples(out, info, row_bytes, bytes),
    }
    assert(out.len == @as(u64, info.width) * info.height);
    return .{ .pixels = out, .width = info.width, .height = info.height };
}

/// `any_samples` into `out`, as the gray it makes.
fn any_samples_gray(out: []u8, info: Info, row_bytes: u64, bytes: []const u8) Gray {
    any_samples(out, info, row_bytes, bytes);
    return .{ .pixels = out, .width = info.width, .height = info.height };
}

/// What an 8-bit sample is read as by `any_samples`: its share of the most it can be.
fn byte_unit(v: u8) f64 {
    const most: f64 = std.math.maxInt(u8);
    return @as(f64, @floatFromInt(v)) / most;
}

/// Each gray byte sample's gray, as `color.of` makes it from what `any_samples` reads.
fn gray_table() [byte_values]u8 {
    var table: [byte_values]u8 = undefined;
    for (&table, 0..) |*t, v| t.* = color.of(.gray, &.{.{ .real = byte_unit(@intCast(v)) }});
    assert(table[0] == 0);
    assert(table[byte_values - 1] == std.math.maxInt(u8));
    return table;
}

/// Byte samples of one component, rows packed with nothing between, each the gray
/// `table` gives it: a gray's, or an indexed space's own table, which `color.of` reads
/// the same index from.
fn through_table(out: []u8, bytes: []const u8, table: *const [byte_values]u8) void {
    assert(out.len == bytes.len);
    assert(out.len > 0);
    for (out, bytes) |*o, v| o.* = table[v];
}

/// RGB byte samples, three a pixel: each component's share of the gray from a table,
/// summed and rounded as `color.of` sums and rounds them.
fn rgb_bytes(out: []u8, bytes: []const u8) void {
    assert(out.len * 3 == bytes.len);
    var shares: [3][byte_values]f64 = undefined;
    for (&shares, color.rgb_weights) |*share, weight| {
        for (share, 0..) |*s, v| s.* = weight * byte_unit(@intCast(v));
    }
    for (out, 0..) |*o, i| {
        const rgb = bytes[i * 3 ..][0..3];
        o.* = color.gray_of(shares[0][rgb[0]] + shares[1][rgb[1]] + shares[2][rgb[2]]);
    }
    assert(shares[0][0] == 0);
}

/// Samples of any depth and colour space, each component read at its depth, made a
/// share of the most it can be (or the other way round, under `/Decode [1 0]`), and the
/// pixel's components made a gray by the space.
fn any_samples(out: []u8, info: Info, row_bytes: u64, bytes: []const u8) void {
    assert(out.len == @as(u64, info.width) * info.height);
    assert(row_bytes * info.height <= bytes.len);
    const per = info.components();
    const bits = info.bits();
    const max_value: f64 = @floatFromInt((@as(u32, 1) << @intCast(bits)) - 1);
    const indexed = switch (info.samples) {
        .stencil => false,
        .colour => |c| c.space == .indexed,
    };
    var comps: [color.components_max]Object = undefined;
    for (0..info.height) |y| {
        const row = bytes[@intCast(y * row_bytes)..][0..@intCast(row_bytes)];
        for (0..info.width) |x| {
            for (0..per) |k| {
                const v = sample(row, (x * per + k) * bits, bits);
                var unit = @as(f64, @floatFromInt(v)) / max_value;
                if (info.inverted) unit = 1 - unit;
                comps[k] = if (indexed) .{ .integer = v } else .{ .real = unit };
            }
            out[y * info.width + x] = switch (info.samples) {
                .stencil => if (comps[0].real == 0) 0 else std.math.maxInt(u8),
                .colour => |c| color.of(c.space, comps[0..per]),
            };
        }
    }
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
fn blit(
    painter: *Painter,
    ctm: Matrix,
    paint: *const Paint,
    info: Info,
    g: Gray,
) Error!void {
    assert(g.width > 0);
    assert(g.height > 0);
    assert(g.pixels.len == @as(u64, g.width) * g.height);
    const m = ctm;
    const det = m.a * m.d - m.b * m.c;
    if (!(@abs(det) > squashed_area)) return; // Squashed to nothing: nothing to draw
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
    const clip = paint.clip;
    const width = painter.page.width;
    const height = painter.page.height;
    const held: raster.Box = .{
        .x0 = @max(clip.x0, raster.whole_pixel(box[0], width, .down)),
        .y0 = @max(clip.y0, raster.whole_pixel(box[1], height, .down)),
        .x1 = @min(clip.x1, raster.whole_pixel(box[2], width, .down) + 1),
        .y1 = @min(clip.y1, raster.whole_pixel(box[3], height, .down) + 1),
    };
    if (held.x0 >= held.x1 or held.y0 >= held.y1) return;
    // Inside the clip's rectangle, opaque and not a stencil: nothing to blend
    const stored = paint.fill_alpha == 1 and clip.mask == null and info.samples != .stencil;
    if (stored and m.b == 0 and m.c == 0) return blit_upright(painter, inv, g, held);
    for (held.y0..held.y1) |y| {
        for (held.x0..held.x1) |x| {
            const uv = inv.apply(centre(@intCast(x)), centre(@intCast(y)));
            const col = column_at(g, uv[0]) orelse continue;
            const row = row_at(g, uv[1]) orelse continue;
            put(painter, paint, info, @intCast(x), @intCast(y), g.pixels[row * g.width + col]);
        }
    }
}

/// The area in square pixels a picture's unit square may be squashed to and still be
/// drawn: below it, its transform's inverse is too large for an f32 to place a sample
/// by, and a picture so thin shows nothing anyway.
const squashed_area = 1e-9;

/// A column of the screen that no column of the picture falls in.
const outside = std.math.maxInt(u32);

/// The picture upright (neither turned nor slanted), opaque, unmasked, inside the clip's
/// rectangle, as most are: its samples stored as they are, which is what `put` gives
/// with nothing to blend. With the inverse's `b` and `c` nothing, a pixel's column is
/// its x's alone and its row its y's alone, the same numbers `blit` finds at each pixel:
/// each column's found once for every row, each row's once for the whole row.
fn blit_upright(
    painter: *Painter,
    inv: Matrix,
    g: Gray,
    held: raster.Box,
) Error!void {
    assert(held.x0 < held.x1);
    assert(held.y1 <= painter.page.height);
    const columns = try painter.work.alloc(u32, held.x1 - held.x0);
    defer painter.work.free(columns);
    const any_y = centre(held.y0); // Its share of a column is nothing, whatever it is
    for (columns, held.x0..) |*c, x| {
        c.* = column_at(g, inv.apply(centre(@intCast(x)), any_y)[0]) orelse outside;
    }
    const any_x = centre(held.x0);
    for (held.y0..held.y1) |y| {
        const row = row_at(g, inv.apply(any_x, centre(@intCast(y)))[1]) orelse continue;
        const samples_row = g.pixels[row * g.width ..][0..g.width];
        const line = painter.page.buf[y * painter.page.stride ..][held.x0..held.x1];
        for (line, columns) |*pixel, col| {
            if (col != outside) pixel.* = samples_row[col];
        }
    }
}

/// Pixel `v`'s centre, where it's sampled.
fn centre(v: u32) f32 {
    return @as(f32, @floatFromInt(v)) + 0.5;
}

/// The picture's column at `u` across its unit square; null outside it.
fn column_at(g: Gray, u: f32) ?u32 {
    assert(g.width > 0);
    if (!(u >= 0 and u < 1)) return null;
    const width: f32 = @floatFromInt(g.width);
    return @min(g.width - 1, @as(u32, @intFromFloat(u * width)));
}

/// The picture's row at `v` up its unit square, its first row at the top; null outside.
fn row_at(g: Gray, v: f32) ?u32 {
    assert(g.height > 0);
    if (!(v >= 0 and v < 1)) return null;
    const height: f32 = @floatFromInt(g.height);
    return @min(g.height - 1, @as(u32, @intFromFloat((1 - v) * height)));
}

/// One sample onto the page: a stencil paints the fill colour where it's 0.
fn put(painter: *Painter, paint: *const Paint, info: Info, x: u32, y: u32, v: u8) void {
    assert(x < painter.page.width);
    assert(y < painter.page.height);
    const a = paint.fill_alpha * paint.clip.coverage(x, y);
    if (!(a > 0)) return;
    assert(a <= 1); // Each share at most 1, as is their product
    const stencil = info.samples == .stencil;
    if (stencil and v != 0) return;
    const gray: f32 = @floatFromInt(if (stencil) paint.fill else v);
    const at = y * painter.page.stride + x;
    const dst: f32 = @floatFromInt(painter.page.buf[at]);
    // Between the two grays, so not below 0
    painter.page.buf[at] = @intCast(raster.round_whole(dst + (gray - dst) * a));
}

test "an upright picture's samples land as the general path puts them, flipped or not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const size = 40;
    // A 7 by 5 picture, every sample its own gray, drawn at sizes that don't divide
    var pixels: [35]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @intCast(i * 7);
    const g: Gray = .{ .pixels = &pixels, .width = 7, .height = 5 };
    const info: Info = .{
        .width = 7,
        .height = 5,
        .samples = .{ .colour = .{ .space = .gray, .bits = 8 } },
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
    };
    for (placements) |m| {
        var drawn: [2][size * size]u8 = undefined;
        for (&drawn, [2]?painter_mod.Mask{ null, mask }) |*buf, clip_mask| {
            @memset(buf, 0x80);
            const page: Page = .{ .buf = buf, .width = size, .height = size, .stride = size };
            // Neither path fills a shape: no raster
            var painter: Painter = .init(page, undefined, alloc);
            const clip: painter_mod.Clip = .{
                .x0 = 2,
                .y0 = 1,
                .x1 = size - 3,
                .y1 = size - 2,
                .mask = clip_mask,
            };
            const paint: Paint = .{ .clip = clip };
            try blit(&painter, m, &paint, info, g);
        }
        try std.testing.expectEqualSlices(u8, &drawn[1], &drawn[0]);
        try std.testing.expect(std.mem.indexOfNone(u8, &drawn[0], &.{0x80}) != null);
    }
}

test "byte samples of gray, an index and RGB read through tables as the general path does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x70696374);
    var indexed: [byte_values]u8 = undefined;
    prng.random().bytes(&indexed);
    for ([_]color.Space{ .gray, .rgb, .{ .indexed = &indexed } }) |space| {
        const per = space.components();
        const width = byte_values; // Every value at least once, for one component
        const height = 3;
        const bytes = try alloc.alloc(u8, width * height * per);
        prng.random().bytes(bytes);
        for (bytes[0..byte_values], 0..) |*b, v| b.* = @intCast(v);
        const info: Info = .{
            .width = width,
            .height = height,
            .samples = .{ .colour = .{ .space = space, .bits = 8 } },
            .inverted = false,
        };
        const fast = (try samples(alloc, info, bytes)).?;
        const general = try alloc.alloc(u8, width * height);
        any_samples(general, info, width * per, bytes);
        try std.testing.expectEqualSlices(u8, general, fast.pixels);
    }
}

test "a decoder's gray is read as the dictionary says: turned round, or as a stencil" {
    const info: Info = .{
        .width = 3,
        .height = 1,
        .samples = .{ .colour = .{ .space = .gray, .bits = 8 } },
        .inverted = true,
    };
    var gray = [_]u8{ 0, 100, 255 };
    read_as_samples(info, &gray);
    try std.testing.expectEqualSlices(u8, &.{ 255, 155, 0 }, &gray);
    // CMYK's inks the decoder reads turned round already, as `/Decode [1 0 ...]` says
    var cmyk_info = info;
    cmyk_info.samples = .{ .colour = .{ .space = .cmyk, .bits = 8 } };
    var cmyk = [_]u8{ 0, 100, 255 };
    read_as_samples(cmyk_info, &cmyk);
    try std.testing.expectEqualSlices(u8, &.{ 0, 100, 255 }, &cmyk);
    // A stencil painted (0) where black, or where white when turned round
    var stencil_info = info;
    stencil_info.samples = .stencil;
    stencil_info.inverted = false;
    var stencil = [_]u8{ 0, 100, 200 };
    read_as_samples(stencil_info, &stencil);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255 }, &stencil);
    stencil_info.inverted = true;
    var turned = [_]u8{ 0, 100, 200 };
    read_as_samples(stencil_info, &turned);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 0 }, &turned);
}
