//! A PDF's colours as the gray an e-ink panel shows (ISO 32000-1, 8.6): gray as it is,
//! RGB by its luminance, CMYK by the light each ink leaves, Lab by its lightness L*, a
//! colour space a page names (ICC by its number of components, an indexed one through
//! its table, a separation or DeviceN through its tint transform into its alternate
//! space). Every colour becomes gray by `of_numbers`, a picture's samples too. Patterns
//! are painted by the page (page.zig); a pattern's space has no gray of its own but the
//! one a pattern stands in as where it isn't drawn.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const test_files = @import("../pdf/test_files.zig");
const pdf_object = @import("../pdf/object.zig");
const inline_keys = @import("../pdf/inline_keys.zig");
const function = @import("../pdf/function.zig");
const decoded = @import("../gfx/decoded.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;

/// The gray a pattern stands in as where it isn't drawn: a pattern space's colour before
/// one is set, a name no pattern has, a tiling pattern whose tile doesn't fit a page's
/// memory for them (tile.zig). A shape shows, text over it reads.
pub const pattern_gray = 0xd8;
/// The most entries an indexed space's table holds (8.6.6.3).
const index_max = 256;
/// The most components a colour has: a DeviceN space's, its names held to this many
/// (the most a PDF's implementation limits give, annex C), as many as a function takes.
pub const components_max = function.values_max;
/// Lab's lightness L* at its most (8.6.5.4): white.
const lightness_most = 100;
/// Lab's a* and b* reach this far either way unless its `/Range` says (8.6.5.4).
const lab_ab_reach = 100;

/// A space a colour's components are given in directly: the device spaces and those
/// read as them (ICC by its components, the calibrated ones), and Lab. The spaces a
/// separation's or DeviceN's tint transform maps onto (8.6.6.4).
pub const Device = enum {
    gray,
    rgb,
    cmyk,
    lab,

    pub fn components(device: Device) u32 {
        const count: u32 = switch (device) {
            .gray => 1,
            .rgb, .lab => 3,
            .cmyk => 4,
        };
        assert(count >= 1);
        assert(count <= components_max);
        return count;
    }
};

/// A separation or DeviceN space (8.6.6.4, 8.6.6.5): its tints, ink on white, mapped by
/// its tint transform into its alternate space.
const Tint = struct {
    count: u32,
    transform: function.Functions,
    alternate: Device,
};

/// A space an indexed one's table may be given in (8.6.6.3): any but another indexed
/// space or a pattern, so reading one never comes back to an indexed space.
pub const Base = union(enum) {
    gray,
    rgb,
    cmyk,
    lab,
    tint: *const Tint,
    /// A separation or DeviceN whose tint transform can't be read: its tints, as many as
    /// it names, taken as inks on white, the darkest showing.
    inks: u8,

    /// The space it is.
    pub fn space(base: Base) Space {
        const as_space: Space = switch (base) {
            .gray => .gray,
            .rgb => .rgb,
            .cmyk => .cmyk,
            .lab => .lab,
            .tint => |tint| .{ .tint = tint },
            .inks => |count| .{ .inks = count },
        };
        assert(as_space != .indexed); // Never one: a base reads no other table
        assert(as_space != .pattern);
        return as_space;
    }

    // Assertions: a mapping, every value of which is valid.
    fn of_device(device: Device) Base {
        return switch (device) {
            .gray => .gray,
            .rgb => .rgb,
            .cmyk => .cmyk,
            .lab => .lab,
        };
    }
};

pub const Space = union(enum) {
    gray,
    rgb,
    cmyk,
    lab,
    tint: *const Tint,
    inks: u8,
    /// An indexed space: each index's gray, read from its table once.
    indexed: *const [index_max]u8,
    /// A pattern space (8.6.6.2), and the space an uncoloured pattern's colour is given
    /// in, when it names one.
    pattern: ?Base,

    /// How many components a colour in it has.
    pub fn components(space: Space) u32 {
        const count: u32 = switch (space) {
            .gray, .indexed, .pattern => 1,
            .rgb, .lab => 3,
            .cmyk => 4,
            .tint => |tint| tint.count,
            .inks => |count| count,
        };
        assert(count >= 1); // A DeviceN of no names is made one tint
        assert(count <= components_max);
        return count;
    }

    /// The range component `index` of a picture's sample, or of an indexed table's
    /// entry, is decoded into (8.9.5.2, table 90's default `/Decode`; 8.6.6.3): L* from
    /// none to its most, Lab's a* and b* either way as far as they reach, any other
    /// from 0 to 1. An index isn't decoded through it (8.9.5.2: its own bits' range).
    pub fn range(space: Space, index: u32) [2]f64 {
        assert(index < space.components());
        assert(space != .indexed);
        if (space == .lab) {
            if (index == 0) return .{ 0, lightness_most };
            return .{ -lab_ab_reach, lab_ab_reach };
        }
        return .{ 0, 1 };
    }
};

/// The pieces of work making a colour's gray in `space` takes past reading its
/// components, for a page's budget: a tint transform's; none for any other space.
pub fn work_of(space: Space) u32 {
    const pieces: u32 = switch (space) {
        .tint => |tint| tint.transform.work,
        .gray, .rgb, .cmyk, .lab, .inks, .indexed, .pattern => 0,
    };
    if (space != .tint) assert(pieces == 0);
    if (space == .tint) assert(pieces >= 1); // Each output a piece at least
    return pieces;
}

/// A space's initial colour (8.6.5, 8.6.6): black, the first index, or a separation's
/// or DeviceN's tints each 1, full ink.
pub fn initial(space: Space) u8 {
    const full: [components_max]f64 = @splat(1);
    const gray = switch (space) {
        .gray, .rgb, .cmyk, .lab => 0,
        .tint, .inks => of_numbers(space, full[0..space.components()]),
        .indexed => |table| table[0],
        .pattern => pattern_gray,
    };
    if (space == .gray) assert(gray == 0);
    assert(space.components() <= full.len);
    return gray;
}

/// A colour's gray from the components an operator gives in `space`: a component that
/// isn't a number is none.
pub fn of(space: Space, values: []const Object) u8 {
    var numbers: [components_max]f64 = @splat(0);
    const given = @min(values.len, numbers.len);
    for (values[0..given], numbers[0..given]) |item, *number| {
        number.* = item.number() orelse 0;
        if (!std.math.isFinite(number.*)) number.* = 0;
    }
    assert(given <= components_max);
    assert(given <= values.len);
    return of_numbers(space, numbers[0..given]);
}

/// A colour's gray from its components in `space`, as numbers: the one way any colour,
/// a picture's pixel among them, becomes a gray. Components left out are none.
pub fn of_numbers(space: Space, values: []const f64) u8 {
    assert(values.len <= components_max);
    const gray: u8 = switch (space) {
        .gray => device_gray(.gray, values),
        .rgb => device_gray(.rgb, values),
        .cmyk => device_gray(.cmyk, values),
        .lab => device_gray(.lab, values),
        .tint => |tint| tinted(tint, values),
        .inks => |count| inked(values[0..@min(values.len, count)]),
        .indexed => |table| table[index_of(values)],
        .pattern => pattern_gray,
    };
    if (space == .pattern) assert(gray == pattern_gray);
    return gray;
}

/// A colour's gray in a space whose components are given directly.
fn device_gray(device: Device, values: []const f64) u8 {
    assert(values.len <= components_max);
    var channels: [4]f64 = @splat(0);
    const given = @min(values.len, channels.len);
    for (values[0..given], channels[0..given]) |value, *channel| channel.* = value;
    const gray = switch (device) {
        .gray => gray_of(channels[0]),
        // Each component a byte, made gray as a picture's bytes are, so a colour drawn and
        // a picture's pixel of it are the one gray
        .rgb => decoded.luma(
            gray_of(channels[0]),
            gray_of(channels[1]),
            gray_of(channels[2]),
        ),
        // Each ink's light, what it leaves of the paper
        .cmyk => decoded.cmyk_gray(.{
            gray_of(1 - channels[0]),
            gray_of(1 - channels[1]),
            gray_of(1 - channels[2]),
            gray_of(1 - channels[3]),
        }),
        // Lightness alone: a* and b* are hue, which a gray panel can't show
        .lab => gray_of(channels[0] / lightness_most),
    };
    assert(given <= channels.len);
    return gray;
}

/// A separation's or DeviceN's colour (8.6.6.4): its tints, each from 0 to 1, through
/// its tint transform, and the alternate space's colour that gives made a gray.
fn tinted(tint: *const Tint, values: []const f64) u8 {
    assert(tint.transform.inputs == tint.count);
    assert(tint.transform.outputs >= tint.alternate.components());
    var tints: [components_max]f64 = @splat(0);
    for (values[0..@min(values.len, tint.count)], tints[0..@min(values.len, tint.count)]) |v, *t| {
        t.* = std.math.clamp(v, 0, 1);
    }
    var alternate: [components_max]f64 = undefined;
    const outputs = alternate[0..tint.transform.outputs];
    tint.transform.eval(tints[0..tint.count], outputs);
    return device_gray(tint.alternate, outputs);
}

/// Tints taken as inks on white: the darkest shows.
fn inked(values: []const f64) u8 {
    assert(values.len <= components_max);
    var ink: f64 = 0;
    for (values) |value| ink = @max(ink, std.math.clamp(value, 0, 1));
    assert(ink >= 0);
    assert(ink <= 1);
    return gray_of(1 - ink);
}

/// An indexed colour's index: its one component, held within the table.
fn index_of(values: []const f64) u8 {
    const first = if (values.len > 0) values[0] else 0;
    const index: u8 = @intFromFloat(std.math.clamp(first, 0, index_max - 1));
    assert(index < index_max);
    return index;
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
    spaces: *Spaces,
    resources: Dict,
    name_object: Object,
) pdf_document.Error!Space {
    const name = name_object.as_name() orelse return .gray;
    if (by_name(name)) |device_space| return device_space;
    const named_spaces = try doc.dict_of(resources.get("ColorSpace")) orelse return .gray;
    return space_of(doc, work, spaces, named_spaces.get(name) orelse return .gray);
}

/// The colour spaces a page has read, each read once however often it's set or a
/// picture names it, by the object that gives it: a space's tint transform or table
/// is read into the page's memory once, not once for each `cs`.
pub const Spaces = std.AutoHashMapUnmanaged(SpaceKey, Space);

/// A space as the file gives it: an object by number, or an array in place, by its
/// address, as the document keeps what it reads. So an array in place is kept by
/// address only when the document holds it, for the page at least: never an inline
/// picture's, read into the content's room, which the next operators are read into
/// (render/picture.zig `draw_inline`).
const SpaceKey = union(enum) {
    ref: u32,
    array: usize, // usize: an address
};

/// A space by its name alone: a device space, a calibrated one taken as it, or a
/// pattern.
fn by_name(name: []const u8) ?Space {
    if (eq(name, "Pattern")) return .{ .pattern = null };
    const device = device_by_name(name) orelse return null;
    return Base.of_device(device).space();
}

/// A space whose components are given directly, by its name alone: a device space, or
/// a calibrated one taken as it, or Lab.
// Assertions: a lookup of the file's names, each answer valid.
fn device_by_name(given: []const u8) ?Device {
    // An inline picture's space may be abbreviated, an indexed one's base too (8.9.7)
    const name = inline_keys.space_name(given);
    if (eq(name, "DeviceGray") or eq(name, "CalGray")) return .gray;
    if (eq(name, "DeviceRGB") or eq(name, "CalRGB")) return .rgb;
    if (eq(name, "DeviceCMYK")) return .cmyk;
    if (eq(name, "Lab")) return .lab;
    return null;
}

/// The colour space `given` is, a reference to one or one in place: read once a page
/// (`Spaces`), but for a name, which reads nothing.
pub fn space_of(
    doc: *Document,
    work: std.mem.Allocator,
    spaces: *Spaces,
    given: Object,
) pdf_document.Error!Space {
    const object = try doc.deref(given);
    const key: SpaceKey = switch (given) {
        .ref => |ref| .{ .ref = ref.num },
        .array => |array| .{ .array = @intFromPtr(array.ptr) },
        // Nothing kept to read: a device space by name, or no space
        .null, .boolean, .integer, .real, .name, .string, .dict => {
            return read_space(doc, work, object);
        },
    };
    if (spaces.get(key)) |kept| return kept;
    const space = try read_space(doc, work, object);
    try spaces.put(work, key, space);
    assert(spaces.count() > 0);
    return space;
}

/// A colour space as an object: a name, or an array whose first item names its family.
// Assertions: it only reads the file's own object, which may hold anything.
fn read_space(doc: *Document, work: std.mem.Allocator, object: Object) pdf_document.Error!Space {
    if (object == .name) return by_name(object.name) orelse .gray;
    if (object != .array or object.array.len == 0) return .gray;
    const given = (try doc.deref(object.array[0])).as_name() orelse return .gray;
    // An inline picture's indexed space may be abbreviated `/I` (8.9.7, table 94)
    const family = inline_keys.space_name(given);
    // `[/Pattern under]`: an uncoloured pattern's colour given in `under` (8.6.6.2)
    if (eq(family, "Pattern")) {
        if (object.array.len < 2) return .{ .pattern = null };
        return .{ .pattern = try base_of(doc, work, try doc.deref(object.array[1])) };
    }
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
    if (object == .name) return Base.of_device(device_by_name(object.name) orelse return null);
    if (object != .array or object.array.len == 0) return null;
    const family = (try doc.deref(object.array[0])).as_name() orelse return null;
    if (device_by_name(family)) |device| return Base.of_device(device);
    if (eq(family, "ICCBased") and object.array.len >= 2) {
        return Base.of_device(try icc(doc, work, object.array[1]));
    }
    // `[/Separation name alternate tintTransform]`, `[/DeviceN names alternate
    // tintTransform attributes]`
    const tint_items = 4;
    if (eq(family, "Separation")) {
        if (object.array.len < tint_items) return .{ .inks = 1 };
        return try tint_of(doc, work, 1, object.array[2], object.array[3]);
    }
    if (eq(family, "DeviceN") and object.array.len >= 2) {
        const names = try doc.deref(object.array[1]);
        if (names != .array) return .{ .inks = 1 };
        const given: u8 = @intCast(@min(names.array.len, components_max));
        const count = @max(given, 1);
        if (object.array.len < tint_items) return .{ .inks = count };
        return try tint_of(doc, work, count, object.array[2], object.array[3]);
    }
    return null; // Indexed, Pattern, or a family no PDF names
}

/// A separation or DeviceN of `count` tints, mapped by `transform` into `alternate`:
/// their tints taken as inks on white when either can't be read, or the transform gives
/// fewer components than the alternate space has.
fn tint_of(
    doc: *Document,
    work: std.mem.Allocator,
    count: u8,
    alternate_object: Object,
    transform_object: Object,
) pdf_document.Error!Base {
    assert(count >= 1);
    assert(count <= components_max);
    const inks: Base = .{ .inks = count };
    const alternate = try alternate_of(doc, work, try doc.deref(alternate_object)) orelse
        return inks;
    const transform = try function.Functions.read(doc, work, transform_object, count) orelse
        return inks;
    if (transform.outputs < alternate.components()) return inks;
    const tint = try work.create(Tint);
    tint.* = .{ .count = count, .transform = transform, .alternate = alternate };
    return .{ .tint = tint };
}

/// A separation's or DeviceN's alternate space (8.6.6.4): a device space, a calibrated
/// one taken as it, Lab, or ICC by its components; null for any other.
// Assertions: it only reads the file's own object, which may hold anything.
fn alternate_of(
    doc: *Document,
    work: std.mem.Allocator,
    object: Object,
) pdf_document.Error!?Device {
    if (object == .name) return device_by_name(object.name);
    if (object != .array or object.array.len == 0) return null;
    const family = (try doc.deref(object.array[0])).as_name() orelse return null;
    if (device_by_name(family)) |device| return device;
    if (eq(family, "ICCBased") and object.array.len >= 2) {
        return try icc(doc, work, object.array[1]);
    }
    return null;
}

/// An ICC space by its `/N`: gray, RGB or CMYK.
fn icc(doc: *Document, work: std.mem.Allocator, stream: Object) pdf_document.Error!Device {
    if (stream != .ref) return .rgb;
    const icc_stream = try doc.stream(work, stream.ref) orelse return .rgb;
    const components = (icc_stream.dict.get("N") orelse return .rgb).number() orelse return .rgb;
    return if (components == 1) .gray else if (components == 4) .cmyk else .rgb;
}

/// `[/Indexed base hival lookup]`: each index's gray from its colour in `base`, its
/// components a byte each in the lookup table, each spanning its component's range.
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
        // A stream that's damaged, or a picture codec's bytes: a lookup of none
        const size_max = components_max * index_max;
        if (try doc.stream_bytes(work, array[3].ref, size_max)) |unpacked| bytes = unpacked.bytes;
    }
    const table = try work.create([index_max]u8);
    @memset(table, 0);
    const count: u32 = @intFromFloat(std.math.clamp(hival + 1, 0, index_max));
    assert(count <= table.len);
    const byte_most: f64 = std.math.maxInt(u8);
    for (0..count) |i| {
        if ((i + 1) * per > bytes.len) break;
        var components: [components_max]f64 = undefined;
        for (components[0..per], bytes[i * per ..][0..per], 0..) |*component, byte, k| {
            const span = space.range(@intCast(k));
            const share = @as(f64, @floatFromInt(byte)) / byte_most;
            component.* = span[0] + share * (span[1] - span[0]);
        }
        table[i] = of_numbers(space, components[0..per]);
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
    try std.testing.expectEqual(@as(u8, 0), of(.{ .inks = 1 }, &one));
    try std.testing.expectEqual(@as(u8, pattern_gray), of(.{ .pattern = null }, &one));
    // A DeviceN's sixth ink shows as its first does: every tint is read
    const sixth = [_]Object{
        .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 0 },
        .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 1 },
    };
    try std.testing.expectEqual(@as(u8, 0), of(.{ .inks = 6 }, &sixth));
    // Lab by its lightness alone: L* 50 a mid gray, whatever its hue
    const lab = [_]Object{ .{ .integer = 50 }, .{ .integer = 80 }, .{ .integer = -30 } };
    try std.testing.expectEqual(@as(u8, 128), of(.lab, &lab));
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
        try std.testing.expectEqual(Space.gray, try read_space(&doc, alloc, object));
    }
    // One built on a base reads its table through it
    const good = try doc.deref(.{ .ref = .{ .num = 6, .gen = 0 } });
    const space = try read_space(&doc, alloc, good);
    try std.testing.expectEqual(@as(u8, 255), space.indexed[1]);
}

test "an inline picture's indexed space abbreviated, its base too, reads its table" {
    // `[/I /RGB 1 <...>]` (8.9.7, table 94): once, `/I` named no family, read as gray
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog >>",
        "[/I /RGB 1 <000000 ffffff>]",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    const space = try read_space(&doc, alloc, try doc.value(.{ .num = 2, .gen = 0 }));
    try std.testing.expect(space == .indexed);
    try std.testing.expectEqual(@as(u8, 0), space.indexed[0]);
    try std.testing.expectEqual(@as(u8, 255), space.indexed[1]);
}

test "a separation's tint goes through its transform, and an indexed Lab's table spans L*" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A spot colour mapped to a light CMYK cyan, and a DeviceN of two inks to gray, its
    // second ink doing nothing; then a table of Lab colours, white and a mid gray
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog >>",
        "[/Separation /Spot /DeviceCMYK " ++
            "<< /FunctionType 2 /Domain [0 1] /C0 [0 0 0 0] /C1 [0.5 0 0 0] /N 1 >>]",
        "[/Indexed [/Lab << /WhitePoint [0.95 1 1.09] >>] 1 <ff8080 808080>]",
        "[/DeviceN [/A /B] /DeviceGray 5 0 R]",
        try test_files.stream(
            alloc,
            "/FunctionType 4 /Domain [0 1 0 1] /Range [0 1]",
            "{ pop 1 exch sub }",
        ),
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    const separation = try read_space(&doc, alloc, try doc.value(.{ .num = 2, .gen = 0 }));
    try std.testing.expect(separation == .tint);
    // Full tint, half the cyan ink: as CMYK gives it, never black as an ink of its own
    const full = [_]Object{.{ .integer = 1 }};
    try std.testing.expectEqual(decoded.cmyk_gray(.{ 128, 255, 255, 255 }), of(separation, &full));
    try std.testing.expectEqual(of(separation, &full), initial(separation));
    const lab = try read_space(&doc, alloc, try doc.value(.{ .num = 3, .gen = 0 }));
    try std.testing.expectEqual(@as(u8, 255), lab.indexed[0]);
    try std.testing.expectEqual(@as(u8, 128), lab.indexed[1]);
    const device_n = try read_space(&doc, alloc, try doc.value(.{ .num = 4, .gen = 0 }));
    const inks = [_]Object{ .{ .real = 0.25 }, .{ .integer = 1 } };
    try std.testing.expectEqual(@as(u8, 191), of(device_n, &inks));
}
