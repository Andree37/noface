//! A PDF's colours as the gray an e-ink panel shows (ISO 32000-1, 8.6): gray as it is,
//! RGB by its luminance, CMYK by the light each ink leaves, a colour space a page names
//! (ICC by its number of components, an indexed one through its table, a separation by
//! its tint). Patterns are drawn as a light gray until shadings are drawn.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const test_files = @import("../pdf/test_files.zig");
const pdf_object = @import("../pdf/object.zig");
const decoded = @import("../gfx/decoded.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;

/// The gray a pattern fills with until patterns are drawn: a shape shows, text over it reads.
const pattern_gray = 0xd8;
/// The most entries an indexed space's table holds (8.6.6.3).
const index_max = 256;
/// The most components a colour has: a DeviceN space's, its names held to this many
/// (the most a PDF's implementation limits give, annex C).
pub const components_max = 32;
/// A space an indexed one's table may be given in (8.6.6.3): any but another indexed
/// space or a pattern, so reading one never comes back to an indexed space.
pub const Base = union(enum) {
    gray,
    rgb,
    cmyk,
    lab,
    /// A separation or DeviceN: its tints, ink on white.
    tint: u8,

    /// The space it is.
    pub fn space(base: Base) Space {
        const as_space: Space = switch (base) {
            .gray => .gray,
            .rgb => .rgb,
            .cmyk => .cmyk,
            .lab => .lab,
            .tint => |tints| .{ .tint = tints },
        };
        assert(as_space != .indexed); // Never one: a base reads no other table
        assert(as_space != .pattern);
        return as_space;
    }
};

pub const Space = union(enum) {
    gray,
    rgb,
    cmyk,
    lab,
    /// A separation or DeviceN: its tints, ink on white.
    tint: u8,
    /// An indexed space: each index's gray, read from its table once.
    indexed: *const [index_max]u8,
    pattern,

    /// How many components a colour in it has.
    pub fn components(space: Space) u32 {
        const count: u32 = switch (space) {
            .gray, .indexed, .pattern => 1,
            .rgb, .lab => 3,
            .cmyk => 4,
            .tint => |tints| tints,
        };
        assert(count >= 1); // A DeviceN of no names is made one tint
        assert(count <= components_max);
        return count;
    }
};

/// A space's initial colour (8.6.5): black, or the first index, or no ink.
// Assertions: a gray for each space, every value of which is valid.
pub fn initial(space: Space) u8 {
    return switch (space) {
        .gray, .rgb, .cmyk, .lab => 0,
        .tint => 255,
        .indexed => |table| table[0],
        .pattern => pattern_gray,
    };
}

/// A colour's gray from its components in `space`.
pub fn of(space: Space, values: []const Object) u8 {
    const first: f64 = if (values.len > 0) values[0].number() orelse 0 else 0;
    var channels: [4]f64 = @splat(0);
    const given = @min(values.len, channels.len);
    for (values[0..given], channels[0..given]) |item, *channel| channel.* = unit(item);
    const lum: f64 = switch (space) {
        .gray => channels[0],
        // Each component a byte, made gray as a picture's bytes are, so a colour drawn and
        // a picture's pixel of it are the one gray
        .rgb => return decoded.luma(
            gray_of(channels[0]),
            gray_of(channels[1]),
            gray_of(channels[2]),
        ),
        // Each ink's light, what it leaves of the paper
        .cmyk => return decoded.cmyk_gray(.{
            gray_of(1 - channels[0]),
            gray_of(1 - channels[1]),
            gray_of(1 - channels[2]),
            gray_of(1 - channels[3]),
        }),
        .lab => std.math.clamp(first / 100, 0, 1),
        .tint => |count| tint: {
            // The darkest of its inks shows: a DeviceN has as many as its names
            var ink: f64 = 0;
            for (values[0..@min(values.len, count)]) |item| ink = @max(ink, unit(item));
            break :tint 1 - ink;
        },
        .indexed => |table| return table[@intFromFloat(std.math.clamp(first, 0, index_max - 1))],
        .pattern => return pattern_gray,
    };
    assert(lum >= 0 or std.math.isNan(lum));
    assert(given <= values.len);
    return gray_of(lum);
}

/// A component as a share of its most, from 0 to 1.
fn unit(object: Object) f64 {
    return std.math.clamp(object.number() orelse 0, 0, 1);
}

/// A lightness from 0 (black) to 1 (white) as the gray byte it shows as.
pub fn gray_of(lum: f64) u8 {
    const gray: u8 = @intFromFloat(@round(std.math.clamp(lum, 0, 1) * 255));
    assert(!(lum >= 1) or gray == 255); // White at 1 and past it
    return gray;
}

/// The colour space a page's `/ColorSpace` resources name, or a device space by name,
/// what it reads read into `work`, the page's memory.
// Assertions: it looks up the file's own names, whatever they hold.
pub fn named(
    doc: *Document,
    work: std.mem.Allocator,
    resources: Dict,
    name_object: Object,
) pdf_document.Error!Space {
    const name = name_object.as_name() orelse return .gray;
    if (by_name(name)) |device_space| return device_space;
    const spaces = try doc.dict_of(resources.get("ColorSpace")) orelse return .gray;
    return space_of(doc, work, try doc.deref(spaces.get(name) orelse return .gray));
}

/// A space by its name alone: a device space, a calibrated one taken as it, or a
/// pattern.
fn by_name(name: []const u8) ?Space {
    if (eq(name, "Pattern")) return .pattern;
    const base = base_by_name(name) orelse return null;
    return base.space();
}

/// A base space by its name alone: a device space, or a calibrated one taken as it.
fn base_by_name(name: []const u8) ?Base {
    if (eq(name, "DeviceGray") or eq(name, "G") or eq(name, "CalGray")) return .gray;
    if (eq(name, "DeviceRGB") or eq(name, "RGB") or eq(name, "CalRGB")) return .rgb;
    if (eq(name, "DeviceCMYK") or eq(name, "CMYK")) return .cmyk;
    if (eq(name, "Lab")) return .lab;
    return null;
}

/// A colour space as an object: a name, or an array whose first item names its family.
// Assertions: it only reads the file's own object, which may hold anything.
pub fn space_of(doc: *Document, work: std.mem.Allocator, object: Object) pdf_document.Error!Space {
    if (object == .name) return by_name(object.name) orelse .gray;
    if (object != .array or object.array.len == 0) return .gray;
    const family = (try doc.deref(object.array[0])).as_name() orelse return .gray;
    if (eq(family, "Pattern")) return .pattern;
    if (eq(family, "Indexed")) {
        if (object.array.len < 4) return .gray;
        const base = try base_of(doc, work, try doc.deref(object.array[1])) orelse return .gray;
        return indexed(doc, work, base, object.array);
    }
    const base = try base_of(doc, work, object) orelse return .gray;
    return base.space();
}

/// The space an indexed one is built on: null for one that can't be, another indexed
/// space or a pattern among them. So an indexed space naming itself as its base, or
/// one naming another that names it back, is never read again.
// Assertions: it only reads the file's own object, which may hold anything.
fn base_of(doc: *Document, work: std.mem.Allocator, object: Object) pdf_document.Error!?Base {
    if (object == .name) return base_by_name(object.name);
    if (object != .array or object.array.len == 0) return null;
    const family = (try doc.deref(object.array[0])).as_name() orelse return null;
    if (base_by_name(family)) |base| return base;
    if (eq(family, "ICCBased") and object.array.len >= 2) {
        return try icc(doc, work, object.array[1]);
    }
    if (eq(family, "Separation")) return .{ .tint = 1 };
    if (eq(family, "DeviceN") and object.array.len >= 2) {
        const names = try doc.deref(object.array[1]);
        if (names != .array) return .{ .tint = 1 };
        const given: u32 = @intCast(@min(names.array.len, components_max));
        return .{ .tint = @intCast(@max(given, 1)) };
    }
    return null; // Indexed, Pattern, or a family no PDF names
}

/// An ICC space by its `/N`: gray, RGB or CMYK.
fn icc(doc: *Document, work: std.mem.Allocator, stream: Object) pdf_document.Error!Base {
    if (stream != .ref) return .rgb;
    const icc_stream = try doc.stream(work, stream.ref) orelse return .rgb;
    const components = (icc_stream.dict.get("N") orelse return .rgb).number() orelse return .rgb;
    return if (components == 1) .gray else if (components == 4) .cmyk else .rgb;
}

/// `[/Indexed base hival lookup]`: each index's gray from its colour in `base`, its
/// components a byte each in the lookup table.
fn indexed(
    doc: *Document,
    work: std.mem.Allocator,
    base: Base,
    array: []const Object,
) pdf_document.Error!Space {
    assert(array.len >= 4);
    const space = base.space();
    const per = space.components();
    assert(per <= components_max);
    const hival = (try doc.deref(array[2])).number() orelse return .gray;
    const lookup = try doc.deref(array[3]);
    var bytes: []const u8 = "";
    if (lookup == .string) bytes = lookup.string;
    if (array[3] == .ref) {
        if (try doc.stream(work, array[3].ref)) |lookup_stream| {
            const size_max = components_max * index_max;
            if (doc.decoded(work, lookup_stream, size_max)) |lookup_decoded| {
                bytes = lookup_decoded.bytes;
            } else |err| try pdf_document.pass_over(err); // Damaged: a lookup of none
        }
    }
    const table = try work.create([index_max]u8);
    @memset(table, 0);
    const count: u32 = @intFromFloat(std.math.clamp(hival + 1, 0, index_max));
    assert(count <= table.len);
    const byte_most: f64 = std.math.maxInt(u8);
    for (0..count) |i| {
        if ((i + 1) * per > bytes.len) break;
        var comps: [components_max]Object = undefined;
        for (comps[0..per], bytes[i * per ..][0..per]) |*component, byte| {
            component.* = .{ .real = @as(f64, @floatFromInt(byte)) / byte_most };
        }
        table[i] = of(space, comps[0..per]);
    }
    return .{ .indexed = table };
}

fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

test "colours of each space come out as the gray the panel shows" {
    const one = [_]Object{.{ .real = 1 }};
    const half = [_]Object{.{ .real = 0.5 }};
    try std.testing.expectEqual(@as(u8, 255), of(.gray, &one));
    try std.testing.expectEqual(@as(u8, 128), of(.gray, &half));
    const red = [_]Object{ .{ .integer = 1 }, .{ .integer = 0 }, .{ .integer = 0 } };
    // Red's 77 out of 256 of white, its fraction dropped, as a picture's red pixel
    try std.testing.expectEqual(@as(u8, 76), of(.rgb, &red));
    try std.testing.expectEqual(decoded.luma(255, 0, 0), of(.rgb, &red));
    const black_ink = [_]Object{
        .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 1 },
    };
    try std.testing.expectEqual(@as(u8, 0), of(.cmyk, &black_ink));
    // Half of every ink, multiplied: a dark gray, a CMYK JPEG's pixel of it, where adding
    // the inks made it black
    const half_inks: [4]Object = @splat(.{ .real = 0.5 });
    try std.testing.expectEqual(@as(u8, 64), of(.cmyk, &half_inks));
    try std.testing.expectEqual(decoded.cmyk_gray(@splat(128)), of(.cmyk, &half_inks));
    try std.testing.expectEqual(@as(u8, 0), of(.{ .tint = 1 }, &one));
    try std.testing.expectEqual(@as(u8, pattern_gray), of(.pattern, &one));
    // A DeviceN's sixth ink shows as its first does: every tint is read
    const sixth = [_]Object{
        .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 0 },
        .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 1 },
    };
    try std.testing.expectEqual(@as(u8, 0), of(.{ .tint = 6 }, &sixth));
}

test "an indexed space built on itself, or on another built on it, is refused, not read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Object 2 is indexed on itself; 3 on 4, which is indexed on 3; 5 on a pattern.
    // Once, each was read inside itself until the stack ran out
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog >>",
        "[/Indexed 2 0 R 255 <00>]",
        "[/Indexed 4 0 R 255 <00>]",
        "[/Indexed 3 0 R 255 <00>]",
        "[/Indexed /Pattern 0 <00>]",
        "[/Indexed /DeviceGray 1 <00ff>]",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    for (2..6) |num| {
        const object = try doc.deref(.{ .ref = .{ .num = @intCast(num), .gen = 0 } });
        try std.testing.expectEqual(Space.gray, try space_of(&doc, alloc, object));
    }
    // One built on a base reads its table through it
    const good = try doc.deref(.{ .ref = .{ .num = 6, .gen = 0 } });
    const space = try space_of(&doc, alloc, good);
    try std.testing.expectEqual(@as(u8, 255), space.indexed[1]);
}
