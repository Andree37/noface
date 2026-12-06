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
/// The most components a colour has: a DeviceN space's, its names held to this many
/// (the most a PDF's implementation limits give, annex C).
pub const components_max = 32;
/// Red's, green's and blue's shares of a colour's lightness (NTSC luminance), as other
/// readers make RGB gray: also a picture's samples' (picture.zig), read without `of`.
pub const rgb_weights = [3]f64{ 0.3, 0.59, 0.11 };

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
    pub fn space(b: Base) Space {
        return switch (b) {
            .gray => .gray,
            .rgb => .rgb,
            .cmyk => .cmyk,
            .lab => .lab,
            .tint => |t| .{ .tint = t },
        };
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
    pub fn components(s: Space) u32 {
        const n: u32 = switch (s) {
            .gray, .indexed, .pattern => 1,
            .rgb, .lab => 3,
            .cmyk => 4,
            .tint => |t| t,
        };
        assert(n >= 1); // A DeviceN of no names is made one tint
        assert(n <= components_max);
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
    assert(space.components() <= components_max);
    return true;
}

/// A space's initial colour (8.6.5): black, or the first index, or no ink.
// Assertions: a gray for each space, every value of which is valid.
pub fn initial(s: Space) u8 {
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
    const given = @min(o.len, c.len);
    for (o[0..given], c[0..given]) |item, *v| v.* = unit(item);
    const lum: f64 = switch (s) {
        .gray => c[0],
        .rgb => rgb_weights[0] * c[0] + rgb_weights[1] * c[1] + rgb_weights[2] * c[2],
        .cmyk => cmyk: {
            const lit = rgb_weights[0] * c[0] + rgb_weights[1] * c[1] + rgb_weights[2] * c[2];
            break :cmyk 1 - @min(1, lit + c[3]);
        },
        .lab => std.math.clamp(first / 100, 0, 1),
        .tint => |count| tint: {
            // The darkest of its inks shows: a DeviceN has as many as its names
            var ink: f64 = 0;
            for (o[0..@min(o.len, count)]) |item| ink = @max(ink, unit(item));
            break :tint 1 - ink;
        },
        .indexed => |t| return t[@intFromFloat(std.math.clamp(first, 0, index_max - 1))],
        .pattern => return pattern_gray,
    };
    assert(lum >= 0 or std.math.isNan(lum));
    assert(given <= o.len);
    return gray_of(lum);
}

/// A component as a share of its most, from 0 to 1.
fn unit(o: Object) f64 {
    return std.math.clamp(o.number() orelse 0, 0, 1);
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
pub fn space_of(doc: *Document, work: std.mem.Allocator, o: Object) pdf_document.Error!Space {
    if (o == .name) return by_name(o.name) orelse .gray;
    if (o != .array or o.array.len == 0) return .gray;
    const family = (try doc.deref(o.array[0])).as_name() orelse return .gray;
    if (eq(family, "Pattern")) return .pattern;
    if (eq(family, "Indexed")) {
        if (o.array.len < 4) return .gray;
        const base = try base_of(doc, work, try doc.deref(o.array[1])) orelse return .gray;
        return indexed(doc, work, base, o.array);
    }
    const base = try base_of(doc, work, o) orelse return .gray;
    return base.space();
}

/// The space an indexed one is built on: null for one that can't be, another indexed
/// space or a pattern among them. So an indexed space naming itself as its base, or
/// one naming another that names it back, is never read again.
// Assertions: it only reads the file's own object, which may hold anything.
fn base_of(doc: *Document, work: std.mem.Allocator, o: Object) pdf_document.Error!?Base {
    if (o == .name) return base_by_name(o.name);
    if (o != .array or o.array.len == 0) return null;
    const family = (try doc.deref(o.array[0])).as_name() orelse return null;
    if (base_by_name(family)) |b| return b;
    if (eq(family, "ICCBased") and o.array.len >= 2) return try icc(doc, work, o.array[1]);
    if (eq(family, "Separation")) return .{ .tint = 1 };
    if (eq(family, "DeviceN") and o.array.len >= 2) {
        const names = try doc.deref(o.array[1]);
        if (names != .array) return .{ .tint = 1 };
        const given: u32 = @intCast(@min(names.array.len, components_max));
        return .{ .tint = @intCast(@max(given, 1)) };
    }
    return null; // Indexed, Pattern, or a family no PDF names
}

/// An ICC space by its `/N`: gray, RGB or CMYK.
fn icc(doc: *Document, work: std.mem.Allocator, stream: Object) pdf_document.Error!Base {
    if (stream != .ref) return .rgb;
    const s = try doc.stream(work, stream.ref) orelse return .rgb;
    const n = (s.dict.get("N") orelse return .rgb).number() orelse return .rgb;
    return if (n == 1) .gray else if (n == 4) .cmyk else .rgb;
}

/// `[/Indexed base hival lookup]`: each index's gray from its colour in `base`, its
/// components a byte each in the lookup table.
fn indexed(
    doc: *Document,
    work: std.mem.Allocator,
    base: Base,
    a: []const Object,
) pdf_document.Error!Space {
    assert(a.len >= 4);
    const space = base.space();
    const per = space.components();
    assert(per <= components_max);
    const hival = (try doc.deref(a[2])).number() orelse return .gray;
    const lookup = try doc.deref(a[3]);
    var bytes: []const u8 = "";
    if (lookup == .string) bytes = lookup.string;
    if (a[3] == .ref) {
        if (try doc.stream(work, a[3].ref)) |s| {
            bytes = (try doc.decoded(work, s, components_max * index_max)).bytes;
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
        for (comps[0..per], bytes[i * per ..][0..per]) |*c, b| {
            c.* = .{ .real = @as(f64, @floatFromInt(b)) / byte_most };
        }
        table[i] = of(space, comps[0..per]);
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
    const pdf = try pdf_document.test_pdf(alloc, &.{
        "<< /Type /Catalog >>",
        "[/Indexed 2 0 R 255 <00>]",
        "[/Indexed 4 0 R 255 <00>]",
        "[/Indexed 3 0 R 255 <00>]",
        "[/Indexed /Pattern 0 <00>]",
        "[/Indexed /DeviceGray 1 <00ff>]",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    for (2..6) |num| {
        const o = try doc.deref(.{ .ref = .{ .num = @intCast(num), .gen = 0 } });
        try std.testing.expectEqual(Space.gray, try space_of(&doc, alloc, o));
    }
    // One built on a base reads its table through it
    const good = try doc.deref(.{ .ref = .{ .num = 6, .gen = 0 } });
    const space = try space_of(&doc, alloc, good);
    try std.testing.expectEqual(@as(u8, 255), space.indexed[1]);
}
