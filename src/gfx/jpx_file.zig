//! A JPEG 2000 picture's file (ITU-T T.800 | ISO/IEC 15444-1, Annex I): a codestream
//! alone, or a JP2 file's boxes, of which the first codestream box is the picture and
//! the header box's colour specification, palette and component mapping say what its
//! components are. Every box's length is checked against the bytes it's in.
const std = @import("std");
const assert = std.debug.assert;
const decoded = @import("decoded.zig");
const codestream = @import("jpx_codestream.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;

pub const Error = codestream.Error;

/// The JP2 signature box (I.5.1), every JP2 file's first twelve bytes.
pub const signature_box = "\x00\x00\x00\x0cjP  \r\n\x87\n";
/// The box types read (I.5, table I.2).
const box_header = "jp2h";
const box_codestream = "jp2c";
const box_colour = "colr";
const box_palette = "pclr";
const box_mapping = "cmap";
const box_definition = "cdef";
/// A box's header: its length and type, then a longer length when the first is 1 (I.4).
const box_header_bytes = 8;
const box_long_bytes = 16;
/// The colour specification's method of an enumerated space (I.5.3.3, table I.9), and
/// where the space's number is.
const method_enumerated = 1;
const enumerated_at = 3;
/// The enumerated colour spaces (I.5.3.3, table I.10) read.
const enumerated_srgb = 16;
const enumerated_gray = 17;
const enumerated_sycc = 18;
const enumerated_cmyk = 12;
/// A component mapping's channel (I.5.3.5): its component, its type and its column; a
/// type of 1 is a palette's.
const mapping_bytes = 4;
const mapping_type_at = 2;
const mapping_palette = 1;
/// A channel definition (I.5.3.6): its channel, its type and what it's associated
/// with; the types of an opacity channel, plain and premultiplied.
const definition_bytes = 6;
const type_opacity = 1;
const type_premultiplied = 2;
/// The most palette entries kept: a byte's worth, as an index becomes a gray's.
pub const palette_entries_max = 256;
/// The most columns a palette's gray is made of: CMYK's.
const palette_columns_max = 4;

/// What a JP2 file's boxes say of its codestream's components (I.5.3): their colour
/// space, and a palette one of them indexes.
pub const Colour = struct {
    space: Space = .unknown,
    palette: ?Palette = null,
    /// The component that's the picture's opacity, as its channel definition says.
    opacity: ?u16 = null,
};

pub const Space = enum { unknown, gray, rgb, ycc, cmyk };

/// A palette (I.5.3.4) and the component that indexes it (I.5.3.5): each entry's gray.
pub const Palette = struct { grays: [palette_entries_max]u8, component: u16 };

/// The file: its codestream, and its colour.
pub const File = struct { codestream: []const u8, colour: Colour };

/// The codestream and its colour: a codestream alone, or a JP2 file's first codestream
/// box with its header box's colour (I.5).
pub fn read(data: []const u8) Error!File {
    assert(data.len <= std.math.maxInt(u32));
    if (!std.mem.startsWith(u8, data, signature_box)) {
        return .{ .codestream = data, .colour = .{} };
    }
    var colour: Colour = .{};
    var boxes: Boxes = .{ .bytes = data };
    // Each box takes at least its header's bytes
    for (0..data.len / box_header_bytes + 1) |_| {
        const box = try boxes.next() orelse break;
        if (std.mem.eql(u8, &box.kind, box_codestream)) {
            return .{ .codestream = box.content, .colour = colour };
        }
        if (std.mem.eql(u8, &box.kind, box_header)) colour = try read_colour(box.content);
    }
    return error.BadJpx; // No codestream
}

/// A box (I.4): its type and content.
const Box = struct { kind: [4]u8, content: []const u8 };

/// The boxes one after another in `bytes`, each inside them.
const Boxes = struct {
    bytes: []const u8,
    at: u32 = 0,

    fn next(boxes: *Boxes) Error!?Box {
        assert(boxes.at <= boxes.bytes.len);
        if (boxes.at == boxes.bytes.len) return null;
        var reader: codestream.Reader = .{ .bytes = boxes.bytes, .at = boxes.at };
        const short = try reader.int(u32);
        const kind = try reader.int(u32);
        const length: u64 = switch (short) {
            0 => boxes.bytes.len - boxes.at, // To the end (I.4)
            1 => try reader.int(u64),
            else => short,
        };
        const header: u32 = if (short == 1) box_long_bytes else box_header_bytes;
        if (length < header or length > boxes.bytes.len - boxes.at) return error.BadJpx;
        const box: Box = .{
            .kind = @bitCast(std.mem.nativeToBig(u32, kind)),
            .content = boxes.bytes[boxes.at + header ..][0..@intCast(length - header)],
        };
        boxes.at += @intCast(length);
        assert(boxes.at <= boxes.bytes.len);
        return box;
    }
};

/// The colour a JP2 header box gives (I.5.3): its colour specification's enumerated
/// space, and its palette with the component mapping's index into it.
// Assertions: it only reads the file's own boxes, which may hold anything.
fn read_colour(content: []const u8) Error!Colour {
    var colour: Colour = .{};
    var boxes: Boxes = .{ .bytes = content };
    var palette: ?[]const u8 = null;
    var indexing: u16 = 0;
    for (0..content.len / box_header_bytes + 1) |_| {
        const box = try boxes.next() orelse break;
        if (std.mem.eql(u8, &box.kind, box_colour) and colour.space == .unknown) {
            colour.space = space_of(box.content);
        } else if (std.mem.eql(u8, &box.kind, box_palette)) {
            palette = box.content;
        } else if (std.mem.eql(u8, &box.kind, box_mapping)) {
            indexing = indexing_of(box.content);
        } else if (std.mem.eql(u8, &box.kind, box_definition)) {
            colour.opacity = opacity_of(box.content);
        }
    }
    if (palette) |entries| colour.palette = try read_palette(entries, indexing, colour.space);
    return colour;
}

/// A colour specification's space (I.5.3.3): an enumerated one read, any other unknown.
// Assertions: it only reads the file's own box, which may hold anything.
fn space_of(content: []const u8) Space {
    if (content.len < enumerated_at + 4) return .unknown;
    if (content[0] != method_enumerated) return .unknown; // A profile
    return switch (std.mem.readInt(u32, content[enumerated_at..][0..4], .big)) {
        enumerated_gray => .gray,
        enumerated_srgb => .rgb,
        enumerated_sycc => .ycc,
        enumerated_cmyk => .cmyk,
        else => .unknown,
    };
}

/// The component a component mapping box (I.5.3.5) sends through the palette: the
/// first channel's that's mapped through it, else 0.
// Assertions: it only reads the file's own box, which may hold anything.
fn indexing_of(content: []const u8) u16 {
    var at: u32 = 0;
    while (at + mapping_bytes <= content.len) : (at += mapping_bytes) {
        if (content[at + mapping_type_at] == mapping_palette) {
            return std.mem.readInt(u16, content[at..][0..2], .big);
        }
    }
    return 0;
}

/// The component a channel definition box (I.5.3.6) says is the opacity, plain or
/// premultiplied: null for none.
// Assertions: it only reads the file's own box, which may hold anything.
fn opacity_of(content: []const u8) ?u16 {
    var at: u32 = 2; // Past the count, which the box's length says again
    while (at + definition_bytes <= content.len) : (at += definition_bytes) {
        const kind = std.mem.readInt(u16, content[at + 2 ..][0..2], .big);
        if (kind == type_opacity or kind == type_premultiplied) {
            return std.mem.readInt(u16, content[at..][0..2], .big);
        }
    }
    return null;
}

/// A palette box (I.5.3.4): each entry made a gray of its columns as the colour
/// specification's `space` says (`gray_of_channels`).
fn read_palette(content: []const u8, component: u16, space: Space) Error!Palette {
    var reader: codestream.Reader = .{ .bytes = content };
    const entries = try reader.int(u16);
    const columns = try reader.byte();
    if (entries == 0 or columns == 0) return error.BadJpx;
    var depths: [palette_columns_max]u8 = undefined;
    for (0..columns) |index| {
        const depth = ((try reader.byte()) & 0x7f) + 1;
        if (depth > codestream.depth_max) return error.BadJpx;
        if (index < depths.len) depths[index] = depth;
    }
    const read_columns = @min(columns, depths.len);
    var palette: Palette = .{ .grays = @splat(0), .component = component };
    for (palette.grays[0..@min(entries, palette_entries_max)]) |*gray| {
        var channels: [palette_columns_max]u8 = @splat(0);
        for (0..columns) |index| {
            // A column past those kept is read past at a byte's depth
            const depth: u32 = if (index < depths.len) depths[index] else 8;
            const bytes = div_ceil(u32, depth, 8);
            var value: u32 = 0;
            for (0..bytes) |_| value = value << 8 | try reader.byte();
            if (index < depths.len) channels[index] = Levels.of(depth).level(value);
        }
        gray.* = gray_of_channels(space, channels[0..read_columns]);
    }
    assert(read_columns >= 1);
    assert(read_columns <= palette_columns_max);
    return palette;
}

/// How samples of a depth become 8-bit levels, scaled so the most of either is white:
/// times a fixed-point factor and rounded, a multiply a sample, not a division.
pub const Levels = struct {
    most: u32,
    /// 255 over `most`, with `fraction_bits` bits of fraction.
    factor: u64,

    const fraction_bits = 24;

    comptime {
        // The most factor, for a depth of 1, times the most sample of `codestream.depth_max`
        // bits, fits 64 bits
        const factor_most: u64 = std.math.maxInt(u8) << fraction_bits;
        assert(factor_most * std.math.maxInt(u16) <= std.math.maxInt(u64));
        assert(codestream.depth_max == @bitSizeOf(u16));
    }

    pub fn of(depth: u32) Levels {
        assert(depth >= 1);
        assert(depth <= codestream.depth_max);
        const most: u64 = (@as(u64, 1) << @intCast(depth)) - 1;
        const byte_most: u64 = @as(u64, std.math.maxInt(u8)) << fraction_bits;
        const levels: Levels = .{ .most = @intCast(most), .factor = (byte_most + most / 2) / most };
        // The most sample's level is a byte's most, so every level is a byte: checked
        // once a depth, not as each sample is made one
        assert(levels.scaled(levels.most) == std.math.maxInt(u8));
        return levels;
    }

    /// A sample's level, held to the most there is first.
    pub fn level(levels: Levels, value: u32) u8 {
        return @intCast(levels.scaled(@min(value, levels.most)));
    }

    /// A sample at most the most there is, scaled to a byte's levels and rounded.
    fn scaled(levels: Levels, held: u32) u64 {
        const half: u64 = 1 << (fraction_bits - 1);
        return (held * levels.factor + half) >> fraction_bits;
    }
};

/// The gray of a palette entry's channels in `space` (I.5.3.3): a gray, or YCC's luma,
/// its first; RGB's luma; CMYK's inks. A space the file names none of, or one of more
/// channels than the entry has, is taken by the channels' count: one alone (and an
/// opacity), three RGB, four CMYK.
fn gray_of_channels(space: Space, channels: []const u8) u8 {
    assert(channels.len >= 1);
    assert(channels.len <= palette_columns_max);
    const named: Space = switch (space) {
        .gray, .ycc => .gray,
        .rgb => if (channels.len >= 3) .rgb else .unknown,
        .cmyk => if (channels.len >= 4) .cmyk else .unknown,
        .unknown => .unknown,
    };
    const taken: Space = if (named != .unknown) named else switch (channels.len) {
        1, 2 => .gray,
        3 => .rgb,
        else => .cmyk,
    };
    return switch (taken) {
        .gray, .ycc, .unknown => channels[0],
        .rgb => decoded.luma(channels[0], channels[1], channels[2]),
        .cmyk => decoded.cmyk_gray(.{ ~channels[0], ~channels[1], ~channels[2], ~channels[3] }),
    };
}

test "a JP2 file's colour and codestream are found in its boxes" {
    const file = signature_box ++
        "\x00\x00\x00\x25jp2h" ++
        "\x00\x00\x00\x0fcolr\x01\x00\x00\x00\x00\x00\x11" ++
        "\x00\x00\x00\x0epclr\x00\x02\x01\x07\x00\xff" ++
        "\x00\x00\x00\x0ajp2c\xff\x4f";
    const read_file = try read(file);
    try std.testing.expectEqual(Space.gray, read_file.colour.space);
    try std.testing.expectEqualSlices(u8, "\xff\x4f", read_file.codestream);
    const palette = read_file.colour.palette.?;
    try std.testing.expectEqual(@as(u8, 0), palette.grays[0]);
    try std.testing.expectEqual(@as(u8, 255), palette.grays[1]);
}

test "a box longer than its file is refused" {
    try std.testing.expectError(error.BadJpx, read(signature_box ++ "\x00\x00\x01\x00jp2c"));
}
