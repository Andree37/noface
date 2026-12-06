//! A PDF's colours as the gray an e-ink panel shows (ISO 32000-1, 8.6): gray as it is,
//! RGB by its luminance, CMYK by the light each ink leaves, a colour space a page names
//! (ICC by its number of components, an indexed one through its table, a separation by
//! its tint). Patterns are drawn as a light gray until shadings are drawn.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const pdf_object = @import("../pdf/object.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;

/// The gray a pattern fills with until patterns are drawn: a shape shows, text over it reads.
const pattern_gray = 0xd8;
/// The most entries an indexed space's table holds (8.6.6.3).
const index_max = 256;
/// Red's, green's and blue's shares of a colour's lightness (NTSC luminance), as other
/// readers make RGB gray: also a picture's samples' (picture.zig), read without `of`.
pub const rgb_weights = [3]f64{ 0.3, 0.59, 0.11 };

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
    pub fn components(s: Space) u32 {
        const n: u32 = switch (s) {
            .gray, .indexed, .pattern => 1,
            .rgb, .lab => 3,
            .cmyk => 4,
            .tint => |t| t,
        };
        assert(n >= 1); // A DeviceN of no names is made one tint
        assert(n <= 32);
        return n;
    }
};

/// The colour operators (8.6.8): true when `n` was one, its gray put in `fill` or
/// `stroke` and its space in the matching `*_space`.
pub fn set(
    doc: *Document,
    work: std.mem.Allocator,
    fill: *u8,
    stroke: *u8,
    fill_space: *Space,
    stroke_space: *Space,
    resources: Dict,
    n: []const u8,
    o: []const Object,
) pdf_document.Error!bool {
    assert(fill != stroke);
    assert(fill_space != stroke_space);
    const stroking = n.len > 0 and std.ascii.isUpper(n[0]);
    const space = if (stroking) stroke_space else fill_space;
    const gray = if (stroking) stroke else fill;
    if (eq(n, "g") or eq(n, "G")) {
        space.* = .gray;
    } else if (eq(n, "rg") or eq(n, "RG")) {
        space.* = .rgb;
    } else if (eq(n, "k") or eq(n, "K")) {
        space.* = .cmyk;
    } else if (eq(n, "cs") or eq(n, "CS")) {
        if (o.len != 1) return true;
        space.* = try named(doc, work, resources, o[0]);
        gray.* = initial(space.*);
        return true;
    } else if (!(eq(n, "sc") or eq(n, "scn") or eq(n, "SC") or eq(n, "SCN"))) {
        return false;
    }
    gray.* = of(space.*, o);
    assert(space.components() <= 32);
    return true;
}

/// A space's initial colour (8.6.5): black, or the first index, or no ink.
// Assertions: a gray for each space, every value of which is valid.
fn initial(s: Space) u8 {
    return switch (s) {
        .gray, .rgb, .cmyk, .lab => 0,
        .tint => 255,
        .indexed => |t| t[0],
        .pattern => pattern_gray,
    };
}

/// A colour's gray from its components in `s`.
pub fn of(s: Space, o: []const Object) u8 {
    const first: f64 = if (o.len > 0) o[0].number() orelse 0 else 0;
    var c: [4]f64 = @splat(0);
    const given = @min(o.len, 4);
    assert(given <= c.len);
    for (o[0..given], c[0..given]) |item, *v| v.* = std.math.clamp(item.number() orelse 0, 0, 1);
    const lum: f64 = switch (s) {
        .gray => c[0],
        .rgb => rgb_weights[0] * c[0] + rgb_weights[1] * c[1] + rgb_weights[2] * c[2],
        .cmyk => cmyk: {
            const lit = rgb_weights[0] * c[0] + rgb_weights[1] * c[1] + rgb_weights[2] * c[2];
            break :cmyk 1 - @min(1, lit + c[3]);
        },
        .lab => std.math.clamp(first / 100, 0, 1),
        .tint => tint: {
            var ink: f64 = 0;
            for (c[0..@min(o.len, 4)]) |v| ink = @max(ink, v);
            break :tint 1 - ink;
        },
        .indexed => |t| return t[@intFromFloat(std.math.clamp(first, 0, index_max - 1))],
        .pattern => return pattern_gray,
    };
    assert(lum >= 0 or std.math.isNan(lum));
    return gray_of(lum);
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
    if (by_name(name)) |s| return s;
    const spaces = try doc.dict_of(resources.get("ColorSpace")) orelse return .gray;
    return space_of(doc, work, try doc.deref(spaces.get(name) orelse return .gray));
}

// Assertions: a lookup of names, each answer valid.
fn by_name(name: []const u8) ?Space {
    if (eq(name, "DeviceGray") or eq(name, "G") or eq(name, "CalGray")) return .gray;
    if (eq(name, "DeviceRGB") or eq(name, "RGB") or eq(name, "CalRGB")) return .rgb;
    if (eq(name, "DeviceCMYK") or eq(name, "CMYK")) return .cmyk;
    if (eq(name, "Pattern")) return .pattern;
    if (eq(name, "Lab")) return .lab;
    return null;
}

/// A colour space as an object: a name, or an array whose first item names its family.
// Assertions: it only reads the file's own object, which may hold anything.
pub fn space_of(doc: *Document, work: std.mem.Allocator, o: Object) pdf_document.Error!Space {
    if (o == .name) return by_name(o.name) orelse .gray;
    if (o != .array or o.array.len == 0) return .gray;
    const family = (try doc.deref(o.array[0])).as_name() orelse return .gray;
    if (by_name(family)) |s| return s;
    if (eq(family, "ICCBased") and o.array.len >= 2) return icc(doc, work, o.array[1]);
    if (eq(family, "Separation")) return .{ .tint = 1 };
    if (eq(family, "DeviceN") and o.array.len >= 2) {
        const names = try doc.deref(o.array[1]);
        const count: u32 = if (names == .array) @intCast(@min(names.array.len, 32)) else 1;
        return .{ .tint = @intCast(@max(count, 1)) };
    }
    if (eq(family, "Indexed") and o.array.len >= 4) return indexed(doc, work, o.array);
    return .gray;
}

/// An ICC space by its `/N`: gray, RGB or CMYK.
fn icc(doc: *Document, work: std.mem.Allocator, stream: Object) pdf_document.Error!Space {
    if (stream != .ref) return .rgb;
    const s = try doc.stream(work, stream.ref) orelse return .rgb;
    const n = (s.dict.get("N") orelse return .rgb).number() orelse return .rgb;
    return if (n == 1) .gray else if (n == 4) .cmyk else .rgb;
}

/// `[/Indexed base hival lookup]`: each index's gray from its base colour in the table.
fn indexed(doc: *Document, work: std.mem.Allocator, a: []const Object) pdf_document.Error!Space {
    assert(a.len >= 4);
    const base = try space_of(doc, work, try doc.deref(a[1]));
    const per = base.components();
    if (per == 0 or per > 4) return .gray;
    const hival = (try doc.deref(a[2])).number() orelse return .gray;
    const lookup = try doc.deref(a[3]);
    var bytes: []const u8 = "";
    if (lookup == .string) bytes = lookup.string;
    if (a[3] == .ref) {
        if (try doc.stream(work, a[3].ref)) |s| {
            bytes = (try doc.decoded(work, s, 4 * index_max)).bytes;
        }
    }
    const table = try work.create([index_max]u8);
    @memset(table, 0);
    const count: u32 = @intFromFloat(std.math.clamp(hival + 1, 0, index_max));
    assert(count <= table.len);
    for (0..count) |i| {
        if ((i + 1) * per > bytes.len) break;
        var comps: [4]Object = undefined;
        for (0..per) |k| comps[k] = .{ .real = @as(f64, @floatFromInt(bytes[i * per + k])) / 255 };
        table[i] = of(base, comps[0..per]);
    }
    return .{ .indexed = table };
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "colours of each space come out as the gray the panel shows" {
    const one = [_]Object{.{ .real = 1 }};
    const half = [_]Object{.{ .real = 0.5 }};
    try std.testing.expectEqual(@as(u8, 255), of(.gray, &one));
    try std.testing.expectEqual(@as(u8, 128), of(.gray, &half));
    const red = [_]Object{ .{ .integer = 1 }, .{ .integer = 0 }, .{ .integer = 0 } };
    try std.testing.expectEqual(@as(u8, 77), of(.rgb, &red));
    const black_ink = [_]Object{
        .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 1 },
    };
    try std.testing.expectEqual(@as(u8, 0), of(.cmyk, &black_ink));
    try std.testing.expectEqual(@as(u8, 0), of(.{ .tint = 1 }, &one));
    try std.testing.expectEqual(@as(u8, pattern_gray), of(.pattern, &one));
}
