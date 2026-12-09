//! WebP's lossless bitstream (RFC 9649, 3), decoded to ARGB pixels: its header (3.4),
//! its transforms read (3.5) and its entropy-coded image (3.6, 3.7): prefix-coded
//! literals, LZ77 backward references through the distance map, and the colour cache,
//! each pixel's codes chosen by the entropy image's meta prefix codes; then the
//! transforms undone, last first. The picture is held whole, four bytes a pixel, as
//! its backward references and predictor reach anywhere above; its subresolution images
//! and prefix codes are small beside it. The same stream, without its header, is an
//! extended WebP's compressed alpha (2.7.1.2).
//!
//! A stream whose data runs out in its pixels gives the rows decoded before; one that
//! runs out sooner, or holds a code, reference or transform that can't be, is refused.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const decoded = @import("decoded.zig");
const prefix = @import("webp_prefix.zig");
const rows = @import("rows.zig");
const BitReader = prefix.BitReader;

pub const Error = error{ BadWebp, OutOfMemory };

/// What a lossless bitstream starts with (3.4): its signature, then its width and
/// height less one in 14 bits each, whether alpha is used, and its version, 0.
pub const header_bytes = 5;
const signature = 0x2f;
const dimension_bits = 14;
const version_bits = 3;

/// The prefix codes of a group (3.7.2): green with the length prefixes and the cache's
/// indices, red, blue, alpha, and the distance prefixes.
const green_code = 0;
const red_code = 1;
const blue_code = 2;
const alpha_code = 3;
const distance_code = 4;
const codes_in_group = 5;
const literal_count = 256;
const length_prefixes = 24;
const distance_prefixes = 40;
/// The distance codes that name a neighbour (3.6.2.2.1); those past are distances in
/// scan-line order, offset by these.
const neighbour_codes = 120;
/// The colour cache's sizes' bits (3.6.2.3), and its hash's multiplier.
const cache_bits_least = 1;
const cache_bits_most = 11;
const cache_multiplier = 0x1e35a7bd;
/// The transforms, each used once at the most (3.5).
const TransformType = enum(u2) { predictor, colour, subtract_green, colour_indexing };
const transform_types = std.enums.values(TransformType).len;
/// A colour table's most entries (3.5.4).
const table_most = 256;
/// The bits of a subresolution image's blocks are 2 more than written (3.5.1).
const block_bits_least = 2;

comptime {
    assert(literal_count + length_prefixes + (1 << cache_bits_most) == prefix.alphabet_most);
    assert(neighbour_offsets.len == neighbour_codes);
    assert(header_bytes * 8 == 8 + 2 * dimension_bits + 1 + version_bits);
}

/// A lossless picture's size, from its header (3.4): null for data without one, or of a
/// version other than 0.
pub fn frame_size(data: []const u8) ?rows.Size {
    if (data.len < header_bytes or data[0] != signature) return null;
    var reader = BitReader.init(data[1..header_bytes]);
    const width = reader.read(dimension_bits) + 1;
    const height = reader.read(dimension_bits) + 1;
    _ = reader.read(1); // Whether alpha is used: a hint only (3.4)
    if (reader.read(version_bits) != 0) return null;
    assert(width <= 1 << dimension_bits);
    assert(height <= 1 << dimension_bits);
    return .{ .width = width, .height = height };
}

/// A decoded picture: its pixels, alpha, red, green and blue from the high byte down,
/// row after row, in `work`; and how many of its rows are whole: all, or those before
/// its data ran out.
pub const Image = struct {
    pixels: []u32,
    size: rows.Size,
    rows: u32,
};

/// Decodes a lossless bitstream (a 'VP8L' chunk's data).
pub fn decode(work: Allocator, data: []const u8) Error!Image {
    const size = frame_size(data) orelse return error.BadWebp;
    var reader = BitReader.init(data[header_bytes..]);
    const image = try decode_stream(work, &reader, size);
    assert(image.rows <= size.height);
    return image;
}

/// Decodes an image stream without a header, of `size` (2.7.1.2: an alpha chunk's).
pub fn decode_headless(work: Allocator, data: []const u8, size: rows.Size) Error!Image {
    assert(size.width > 0);
    assert(size.height > 0);
    var reader = BitReader.init(data);
    return decode_stream(work, &reader, size);
}

/// The image stream (3.8.1, `image-stream`): its transforms, its pixels, and the
/// transforms undone.
fn decode_stream(work: Allocator, reader: *BitReader, size: rows.Size) Error!Image {
    const count = @as(u64, size.width) * size.height;
    if (count > decoded.pixels_max) return error.BadWebp;
    const pixels = try work.alloc(u32, @intCast(count));
    var transforms: Transforms = .{};
    var width = size.width;
    try transforms.read_all(work, reader, &width, size.height);
    const coded = pixels[0..@intCast(@as(u64, width) * size.height)];
    const coded_size: rows.Size = .{ .width = width, .height = size.height };
    const whole = try decode_spatial(work, reader, coded_size, coded);
    transforms.undo(pixels, whole);
    assert(whole <= size.height);
    assert(width <= size.width); // A colour table's bundling only narrows
    return .{ .pixels = pixels, .size = size, .rows = whole };
}

/// A transform (3.5): its type, the width of the image it's undone on (as its output
/// has it), and its data: a predictor's or colour transform's subresolution image, its
/// blocks `bits` a side, or a colour table and the bits its indices are bundled by.
const Transform = struct {
    kind: TransformType,
    width: u32,
    bits: u5 = 0,
    image: []const u32 = &.{},
    image_width: u32 = 0,
    table: [table_most]u32 = @splat(0),
};

/// The transforms read, in order.
const Transforms = struct {
    list: [transform_types]Transform = undefined,
    count: u32 = 0,
    seen: std.EnumSet(TransformType) = .empty,

    /// Reads the transforms (3.5, 3.8.2), `width` narrowed by a colour table's bundling
    /// for those after it.
    fn read_all(
        transforms: *Transforms,
        work: Allocator,
        reader: *BitReader,
        width: *u32,
        height: u32,
    ) Error!void {
        assert(width.* > 0);
        assert(transforms.count == 0);
        // Each type once: a fifth is one again, refused
        for (0..transform_types + 1) |_| {
            if (!reader.flag()) return;
            const kind: TransformType = @fromBackingInt(@as(u2, @intCast(reader.read(2))));
            if (transforms.seen.contains(kind)) return error.BadWebp;
            transforms.seen.insert(kind);
            const transform = &transforms.list[transforms.count];
            transform.* = .{ .kind = kind, .width = width.* };
            switch (kind) {
                .predictor, .colour => try read_blocks(work, reader, transform, height),
                .subtract_green => {},
                .colour_indexing => {
                    try read_table(reader, transform);
                    width.* = div_ceil(u32, width.*, @as(u32, 1) << transform.bits);
                },
            }
            transforms.count += 1;
        }
        unreachable; // A fifth transform repeats a type, and is refused above
    }

    /// Undoes the transforms on the first `whole` rows, last first (3.5).
    fn undo(transforms: *const Transforms, pixels: []u32, whole: u32) void {
        assert(transforms.count <= transform_types);
        var index = transforms.count;
        for (0..transforms.count) |_| {
            index -= 1;
            const transform = &transforms.list[index];
            switch (transform.kind) {
                .predictor => undo_predictor(transform, pixels, whole),
                .colour => undo_colour(transform, pixels, whole),
                .subtract_green => undo_subtract_green(pixels[0 .. transform.width * whole]),
                .colour_indexing => undo_indexing(transform, pixels, whole),
            }
        }
        assert(index == 0);
    }
};

/// A predictor's or colour transform's data (3.5.1, 3.5.2): its blocks' bits and its
/// subresolution image, one pixel a block.
fn read_blocks(work: Allocator, reader: *BitReader, transform: *Transform, height: u32) Error!void {
    assert(transform.width > 0);
    const bits: u5 = @intCast(reader.read(3) + block_bits_least);
    const block = @as(u32, 1) << bits;
    const size: rows.Size = .{
        .width = div_ceil(u32, transform.width, block),
        .height = div_ceil(u32, height, block),
    };
    const image = try work.alloc(u32, @intCast(@as(u64, size.width) * size.height));
    try decode_entropy_coded(reader, size, image);
    transform.bits = bits;
    transform.image = image;
    transform.image_width = size.width;
    assert(transform.image.len == @as(u64, size.width) * size.height);
}

/// A colour indexing transform's table (3.5.4): its entries subtraction-coded, those
/// past its size transparent black; and the bits its indices are bundled by.
fn read_table(reader: *BitReader, transform: *Transform) Error!void {
    const size = reader.read(8) + 1;
    try decode_entropy_coded(reader, .{ .width = size, .height = 1 }, transform.table[0..size]);
    for (1..size) |index| {
        transform.table[index] = add_pixels(transform.table[index], transform.table[index - 1]);
    }
    transform.bits = if (size <= 2) 3 else if (size <= 4) 2 else if (size <= 16) 1 else 0;
    assert(size <= table_most);
    assert(transform.bits <= 3);
}

/// The colour cache (3.6.2.3): its size's bits (0 for none) and its colours.
const Cache = struct {
    bits: u5 = 0,
    colours: [1 << cache_bits_most]u32 = @splat(0),

    /// `color-cache-info` (3.8.3).
    fn of(reader: *BitReader) Error!Cache {
        var cache: Cache = .{};
        if (reader.flag()) {
            const bits = reader.read(4);
            if (bits < cache_bits_least or bits > cache_bits_most) return error.BadWebp;
            cache.bits = @intCast(bits);
        }
        assert(cache.bits <= cache_bits_most);
        assert(cache.size() <= cache.colours.len);
        return cache;
    }

    fn size(cache: *const Cache) u32 {
        return if (cache.bits == 0) 0 else @as(u32, 1) << cache.bits;
    }

    fn insert(cache: *Cache, pixel: u32) void {
        if (cache.bits == 0) return;
        cache.colours[(cache_multiplier *% pixel) >> @intCast(32 - @as(u32, cache.bits))] = pixel;
    }
};

/// A prefix code group (3.7.2).
const Group = struct { codes: [codes_in_group]prefix.Code };

/// The symbols a group's codes keep sorted, with a cache of `cache_size`.
fn group_symbols(cache_size: u32) u32 {
    return literal_count + length_prefixes + cache_size + 3 * literal_count + distance_prefixes;
}

/// The most symbols a group's codes keep: with the largest colour cache.
const group_symbols_most = prefix.alphabet_most + 3 * literal_count + distance_prefixes;

comptime {
    assert(group_symbols(1 << cache_bits_most) == group_symbols_most);
}

/// Reads a group's five codes (3.7.2.1), their sorted symbols in `symbols`.
fn read_group(group: *Group, reader: *BitReader, cache_size: u32, symbols: []u16) Error!void {
    assert(symbols.len == group_symbols(cache_size));
    const alphabets = [codes_in_group]u32{
        literal_count + length_prefixes + cache_size,
        literal_count,
        literal_count,
        literal_count,
        distance_prefixes,
    };
    var at: u32 = 0;
    for (&group.codes, alphabets) |*code, alphabet| {
        try prefix.read(code, reader, alphabet, symbols[at..][0..alphabet]);
        at += alphabet;
    }
    assert(at == symbols.len);
}

/// A subresolution image or a colour table (3.8.3, `entropy-coded-image`): a colour
/// cache, one group, its pixels into `out`, which must be whole.
fn decode_entropy_coded(reader: *BitReader, size: rows.Size, out: []u32) Error!void {
    assert(out.len == @as(u64, size.width) * size.height);
    var cache = try Cache.of(reader);
    var group: Group = undefined;
    var symbols: [group_symbols_most]u16 = undefined;
    const kept = group_symbols(cache.size());
    try read_group(&group, reader, cache.size(), symbols[0..kept]);
    const groups = (&group)[0..1];
    const whole = try read_pixels(reader, groups, null, &cache, size.width, out, .whole);
    assert(whole == size.height);
}

/// Which group codes each block of a picture (3.7.2.2): the entropy image, a pixel a
/// block, its red and green the block's meta prefix code, and each code's group among
/// those kept (`dense`).
const Meta = struct {
    bits: u5,
    width: u32,
    image: []const u32,
    dense: []const u32,

    fn group_at(meta: *const Meta, x: u32, y: u32) u32 {
        const pixel = meta.image[(y >> meta.bits) * meta.width + (x >> meta.bits)];
        return meta.dense[(pixel >> 8) & 0xffff];
    }
};

/// The picture's own pixels (3.8.3, `spatially-coded-image`): a colour cache, its meta
/// prefix codes, the groups, and its pixels into `out`: how many rows are whole. The
/// groups no block uses are read past, not kept.
fn decode_spatial(work: Allocator, reader: *BitReader, size: rows.Size, out: []u32) Error!u32 {
    assert(out.len == @as(u64, size.width) * size.height);
    var cache = try Cache.of(reader);
    var meta_kept: Meta = undefined;
    var meta: ?*const Meta = null;
    var group_count: u32 = 1;
    var kept_count: u32 = 1;
    if (reader.flag()) {
        group_count = try read_meta(work, reader, size, &meta_kept);
        kept_count = 0;
        for (meta_kept.dense) |index| {
            if (index != unused_group) kept_count += 1;
        }
        meta = &meta_kept;
    }
    const each = group_symbols(cache.size());
    const groups = try work.alloc(Group, kept_count);
    defer work.free(groups);
    const symbols = try work.alloc(u16, @intCast(@as(u64, kept_count) * each));
    defer work.free(symbols);
    var passed: Group = undefined;
    var passed_symbols: [group_symbols_most]u16 = undefined;
    var kept: u32 = 0;
    for (0..group_count) |code| {
        const used = if (meta) |m| m.dense[code] != unused_group else true;
        if (used) {
            try read_group(&groups[kept], reader, cache.size(), symbols[kept * each ..][0..each]);
            kept += 1;
        } else {
            try read_group(&passed, reader, cache.size(), passed_symbols[0..each]);
        }
    }
    assert(kept == kept_count);
    return read_pixels(reader, groups, meta, &cache, size.width, out, .rows_reached);
}

/// A meta prefix code no block uses: its group is read past.
const unused_group = std.math.maxInt(u32);

/// The entropy image (3.7.2.2.1) and each meta prefix code's group among those kept,
/// numbered in order: how many groups the stream has, one more than the largest code.
fn read_meta(work: Allocator, reader: *BitReader, size: rows.Size, meta: *Meta) Error!u32 {
    const bits: u5 = @intCast(reader.read(3) + block_bits_least);
    const block = @as(u32, 1) << bits;
    const image_size: rows.Size = .{
        .width = div_ceil(u32, size.width, block),
        .height = div_ceil(u32, size.height, block),
    };
    const image = try work.alloc(u32, @intCast(@as(u64, image_size.width) * image_size.height));
    try decode_entropy_coded(reader, image_size, image);
    var largest: u32 = 0;
    for (image) |pixel| largest = @max(largest, (pixel >> 8) & 0xffff);
    const dense = try work.alloc(u32, largest + 1);
    @memset(dense, unused_group);
    for (image) |pixel| dense[(pixel >> 8) & 0xffff] = 0;
    var next: u32 = 0;
    for (dense) |*index| {
        if (index.* == unused_group) continue;
        index.* = next;
        next += 1;
    }
    meta.* = .{ .bits = bits, .width = image_size.width, .image = image, .dense = dense };
    assert(next >= 1);
    assert(next <= image.len);
    return largest + 1;
}

/// Whether a picture's rows may stop where its data runs out, or must all be there.
const Reach = enum { whole, rows_reached };

/// Decodes pixels (3.7.2.3) into `out`, `width` a row, with `groups` (chosen by `meta`
/// when there are several) and `cache`: how many rows are whole, all of them unless
/// the data ran out and `reach` lets it, when they're those before the symbol that ran
/// past it.
fn read_pixels(
    reader: *BitReader,
    groups: []const Group,
    meta: ?*const Meta,
    cache: *Cache,
    width: u32,
    out: []u32,
    reach: Reach,
) Error!u32 {
    assert(width > 0);
    assert(out.len % width == 0);
    const total: u32 = @intCast(out.len);
    var at: u32 = 0;
    var x: u32 = 0;
    var y: u32 = 0;
    // Each turn makes at least one pixel
    for (0..total) |_| {
        if (at == total) break;
        const group = if (meta) |m| &groups[m.group_at(x, y)] else &groups[0];
        const start = at;
        const symbol = group.codes[green_code].decode(reader);
        if (symbol < literal_count) {
            const pixel = read_literal(reader, group, symbol);
            if (reader.overran()) return reached(reach, start, width);
            out[at] = pixel;
            cache.insert(pixel);
            at += 1;
        } else if (symbol < literal_count + length_prefixes) {
            const length = prefix_value(symbol - literal_count, reader);
            const distance_prefix = group.codes[distance_code].decode(reader);
            const distance = plane_distance(prefix_value(distance_prefix, reader), width);
            if (reader.overran()) return reached(reach, start, width);
            if (distance > at or length > total - at) return error.BadWebp;
            copy(out, at, distance, length, cache);
            at += length;
        } else {
            const pixel = cache.colours[symbol - literal_count - length_prefixes];
            if (reader.overran()) return reached(reach, start, width);
            out[at] = pixel;
            cache.insert(pixel);
            at += 1;
        }
        x += at - start;
        if (x >= width) {
            y += x / width;
            x %= width;
        }
    }
    assert(at == total);
    return total / width;
}

/// The rows whole before `start`, when the data ran out there and `reach` lets it.
fn reached(reach: Reach, start: u32, width: u32) Error!u32 {
    assert(width > 0);
    return switch (reach) {
        .whole => error.BadWebp,
        .rows_reached => start / width,
    };
}

/// A literal pixel (3.6.2.1): its green read, then red, blue and alpha.
fn read_literal(reader: *BitReader, group: *const Group, green: u16) u32 {
    assert(green < literal_count);
    const red: u32 = group.codes[red_code].decode(reader);
    const blue: u32 = group.codes[blue_code].decode(reader);
    const alpha: u32 = group.codes[alpha_code].decode(reader);
    // The codes of these have 256 symbols: each fits its byte
    assert(red < literal_count);
    assert(alpha < literal_count);
    return alpha << 24 | red << 16 | @as(u32, green) << 8 | blue;
}

/// Copies `length` pixels from `distance` back (3.6.2.2), each into the cache: one by
/// one, as a copy may reach into itself.
fn copy(out: []u32, at: u32, distance: u32, length: u32, cache: *Cache) void {
    assert(distance >= 1);
    assert(distance <= at);
    for (out[at..][0..length], at..) |*pixel, index| {
        pixel.* = out[index - distance];
        cache.insert(pixel.*);
    }
}

/// A length's or distance's value from its prefix code and extra bits (3.6.2.2).
fn prefix_value(code: u32, reader: *BitReader) u32 {
    assert(code < distance_prefixes);
    if (code < 4) return code + 1;
    const extra: u6 = @intCast((code - 2) >> 1);
    const offset = (2 + (code & 1)) << @intCast(extra);
    return offset + reader.read(extra) + 1;
}

/// The neighbourhood the smallest distance codes name (3.6.2.2.1): each (x, y) back.
const neighbour_offsets = [_][2]i8{
    .{ 0, 1 },  .{ 1, 0 },  .{ 1, 1 },  .{ -1, 1 }, .{ 0, 2 },  .{ 2, 0 },
    .{ 1, 2 },  .{ -1, 2 }, .{ 2, 1 },  .{ -2, 1 }, .{ 2, 2 },  .{ -2, 2 },
    .{ 0, 3 },  .{ 3, 0 },  .{ 1, 3 },  .{ -1, 3 }, .{ 3, 1 },  .{ -3, 1 },
    .{ 2, 3 },  .{ -2, 3 }, .{ 3, 2 },  .{ -3, 2 }, .{ 0, 4 },  .{ 4, 0 },
    .{ 1, 4 },  .{ -1, 4 }, .{ 4, 1 },  .{ -4, 1 }, .{ 3, 3 },  .{ -3, 3 },
    .{ 2, 4 },  .{ -2, 4 }, .{ 4, 2 },  .{ -4, 2 }, .{ 0, 5 },  .{ 3, 4 },
    .{ -3, 4 }, .{ 4, 3 },  .{ -4, 3 }, .{ 5, 0 },  .{ 1, 5 },  .{ -1, 5 },
    .{ 5, 1 },  .{ -5, 1 }, .{ 2, 5 },  .{ -2, 5 }, .{ 5, 2 },  .{ -5, 2 },
    .{ 4, 4 },  .{ -4, 4 }, .{ 3, 5 },  .{ -3, 5 }, .{ 5, 3 },  .{ -5, 3 },
    .{ 0, 6 },  .{ 6, 0 },  .{ 1, 6 },  .{ -1, 6 }, .{ 6, 1 },  .{ -6, 1 },
    .{ 2, 6 },  .{ -2, 6 }, .{ 6, 2 },  .{ -6, 2 }, .{ 4, 5 },  .{ -4, 5 },
    .{ 5, 4 },  .{ -5, 4 }, .{ 3, 6 },  .{ -3, 6 }, .{ 6, 3 },  .{ -6, 3 },
    .{ 0, 7 },  .{ 7, 0 },  .{ 1, 7 },  .{ -1, 7 }, .{ 5, 5 },  .{ -5, 5 },
    .{ 7, 1 },  .{ -7, 1 }, .{ 4, 6 },  .{ -4, 6 }, .{ 6, 4 },  .{ -6, 4 },
    .{ 2, 7 },  .{ -2, 7 }, .{ 7, 2 },  .{ -7, 2 }, .{ 3, 7 },  .{ -3, 7 },
    .{ 7, 3 },  .{ -7, 3 }, .{ 5, 6 },  .{ -5, 6 }, .{ 6, 5 },  .{ -6, 5 },
    .{ 8, 0 },  .{ 4, 7 },  .{ -4, 7 }, .{ 7, 4 },  .{ -7, 4 }, .{ 8, 1 },
    .{ 8, 2 },  .{ 6, 6 },  .{ -6, 6 }, .{ 8, 3 },  .{ 5, 7 },  .{ -5, 7 },
    .{ 7, 5 },  .{ -7, 5 }, .{ 8, 4 },  .{ 6, 7 },  .{ -6, 7 }, .{ 7, 6 },
    .{ -7, 6 }, .{ 8, 5 },  .{ 7, 7 },  .{ -7, 7 }, .{ 8, 6 },  .{ 8, 7 },
};

/// A distance code's distance back in scan-line order (3.6.2.2.1), at least 1.
fn plane_distance(code: u32, width: u32) u32 {
    assert(code >= 1);
    assert(width > 0);
    if (code > neighbour_codes) return code - neighbour_codes;
    const offset = neighbour_offsets[code - 1];
    const distance = @as(i64, offset[0]) + @as(i64, offset[1]) * width;
    return @intCast(@max(distance, 1));
}

/// Each byte of two pixels added, apart.
fn add_pixels(a: u32, b: u32) u32 {
    const alpha_green = (a & 0xff00ff00) +% (b & 0xff00ff00);
    const red_blue = (a & 0x00ff00ff) +% (b & 0x00ff00ff);
    return (alpha_green & 0xff00ff00) | (red_blue & 0x00ff00ff);
}

/// Each byte of two pixels averaged, rounded down (3.5.1, `Average2`).
fn average2(a: u32, b: u32) u32 {
    return (((a ^ b) & 0xfefefefe) >> 1) +% (a & b);
}

fn channel(pixel: u32, shift: u5) i32 {
    return @intCast((pixel >> shift) & 0xff);
}

/// Of the pixels left and above, the one nearer to their gradient's estimate
/// (3.5.1, `Select`).
// Assertions: arithmetic on pixels' channels, every value of which is valid
fn select(left: u32, top: u32, top_left: u32) u32 {
    var to_left: i32 = 0;
    var to_top: i32 = 0;
    for ([_]u5{ 24, 16, 8, 0 }) |shift| {
        const estimate = channel(left, shift) + channel(top, shift) - channel(top_left, shift);
        to_left += @intCast(@abs(estimate - channel(left, shift)));
        to_top += @intCast(@abs(estimate - channel(top, shift)));
    }
    return if (to_left < to_top) left else top;
}

/// Each channel of `a + b - c`, clamped (3.5.1, `ClampAddSubtractFull`), or of
/// `a + (a - b) / 2` (`ClampAddSubtractHalf`, rounded toward zero, as C divides).
// Assertions: arithmetic on pixels' channels, every value of which is valid
fn clamped_full(a: u32, b: u32, c: u32) u32 {
    var pixel: u32 = 0;
    for ([_]u5{ 24, 16, 8, 0 }) |shift| {
        const value = channel(a, shift) + channel(b, shift) - channel(c, shift);
        pixel |= @as(u32, @intCast(std.math.clamp(value, 0, 255))) << shift;
    }
    return pixel;
}

// Assertions: arithmetic on pixels' channels, every value of which is valid
fn clamped_half(a: u32, b: u32) u32 {
    var pixel: u32 = 0;
    for ([_]u5{ 24, 16, 8, 0 }) |shift| {
        const value = channel(a, shift) + @divTrunc(channel(a, shift) - channel(b, shift), 2);
        pixel |= @as(u32, @intCast(std.math.clamp(value, 0, 255))) << shift;
    }
    return pixel;
}

/// Opaque black, the first pixel's prediction (3.5.1, mode 0).
const black: u32 = 0xff000000;

/// A pixel's prediction in `mode` (3.5.1, table 2) from its neighbours left, above,
/// above-left and above-right. Modes 14 and 15, which the format doesn't name, predict
/// as 0 does.
// Assertions: a table of pixels' predictions, every value of which is valid
fn predict(mode: u32, left: u32, top: u32, top_left: u32, top_right: u32) u32 {
    assert(mode < 16);
    return switch (mode) {
        1 => left,
        2 => top,
        3 => top_right,
        4 => top_left,
        5 => average2(average2(left, top_right), top),
        6 => average2(left, top_left),
        7 => average2(left, top),
        8 => average2(top_left, top),
        9 => average2(top, top_right),
        10 => average2(average2(left, top_left), average2(top, top_right)),
        11 => select(left, top, top_left),
        12 => clamped_full(left, top, top_left),
        13 => clamped_half(average2(left, top), top_left),
        else => black,
    };
}

/// Undoes the predictor transform on the first `whole` rows (3.5.1), in scan-line
/// order, each pixel's prediction from those already undone: the top row from the left,
/// the left column from above. The rightmost pixel's above-right is its own row's
/// first, as the pixels lie.
fn undo_predictor(transform: *const Transform, pixels: []u32, whole: u32) void {
    const width = transform.width;
    assert(transform.kind == .predictor);
    assert(@as(u64, width) * whole <= pixels.len);
    for (0..whole) |y_index| {
        const y: u32 = @intCast(y_index);
        const line = y * width;
        for (0..width) |x_index| {
            const x: u32 = @intCast(x_index);
            const at = line + x;
            var prediction = black;
            if (y == 0) {
                if (x > 0) prediction = pixels[at - 1];
            } else if (x == 0) {
                prediction = pixels[at - width];
            } else {
                const block_at = (y >> transform.bits) * transform.image_width +
                    (x >> transform.bits);
                const mode = (transform.image[block_at] >> 8) & 0xf;
                const above = at - width;
                const left = pixels[at - 1];
                const up = pixels[above];
                prediction = predict(mode, left, up, pixels[above - 1], pixels[above + 1]);
            }
            pixels[at] = add_pixels(pixels[at], prediction);
        }
    }
}

/// `ColorTransformDelta` (3.5.2): a 3.5 fixed-point factor times a channel, both
/// signed bytes.
fn colour_delta(factor: u32, value: u32) u32 {
    const product = @as(i32, @as(i8, @bitCast(@as(u8, @truncate(factor))))) *
        @as(i8, @bitCast(@as(u8, @truncate(value))));
    return @bitCast(product >> 5);
}

/// Undoes the colour transform on the first `whole` rows (3.5.2, `InverseTransform`):
/// red from green, then blue from green and the red undone.
fn undo_colour(transform: *const Transform, pixels: []u32, whole: u32) void {
    const width = transform.width;
    assert(transform.kind == .colour);
    assert(@as(u64, width) * whole <= pixels.len);
    for (0..whole) |y| {
        const block_line = (@as(u32, @intCast(y)) >> transform.bits) * transform.image_width;
        for (pixels[y * width ..][0..width], 0..) |*pixel, x| {
            const element = transform.image[block_line + (@as(u32, @intCast(x)) >> transform.bits)];
            const green = pixel.* >> 8;
            const red = ((pixel.* >> 16) +% colour_delta(element, green)) & 0xff;
            var blue = pixel.* +% colour_delta(element >> 8, green);
            blue = (blue +% colour_delta(element >> 16, red)) & 0xff;
            pixel.* = (pixel.* & 0xff00ff00) | red << 16 | blue;
        }
    }
}

/// Undoes the subtract-green transform (3.5.3): green added back to red and blue.
fn undo_subtract_green(pixels: []u32) void {
    for (pixels) |*pixel| {
        const green = (pixel.* >> 8) & 0xff;
        pixel.* = add_pixels(pixel.*, green << 16 | green);
    }
}

/// Undoes the colour indexing transform on the first `whole` rows (3.5.4): each index,
/// a bundle's bits of green, its table's colour, the rows widened in place from the
/// last pixel back, as each pixel's index lies at or before it.
fn undo_indexing(transform: *const Transform, pixels: []u32, whole: u32) void {
    const width = transform.width;
    assert(transform.kind == .colour_indexing);
    assert(@as(u64, width) * whole <= pixels.len);
    const bits = transform.bits;
    const packed_width = div_ceil(u32, width, @as(u32, 1) << bits);
    const index_bits: u5 = @intCast(@as(u32, 8) >> bits);
    const index_mask = (@as(u32, 1) << index_bits) - 1;
    var y = whole;
    for (0..whole) |_| {
        y -= 1;
        var x = width;
        for (0..width) |_| {
            x -= 1;
            const bundle = pixels[y * packed_width + (x >> bits)];
            const shift: u5 = @intCast((x & ((@as(u32, 1) << bits) - 1)) * index_bits);
            const index = (bundle >> 8 >> shift) & index_mask;
            pixels[y * width + x] = transform.table[index];
        }
    }
    assert(y == 0);
}
