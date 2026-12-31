//! A PDF's colours as the gray an e-ink panel shows (ISO 32000-1, 8.6): gray as it is, RGB
//! by its luminance, CMYK by the light each ink leaves, Lab by its lightness L*, and the
//! spaces a page names by those they're built on. Every colour becomes gray by
//! `of_numbers`, a picture's samples too.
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

/// The gray a pattern stands in as where it isn't drawn: a shape filled with it shows, and
/// text over it reads.
pub const pattern_gray = 0xd8;
/// The most entries an indexed space's table holds (8.6.6.3).
const index_max = 256;
/// The items of `[/Indexed base hival lookup]` (8.6.6.3).
const indexed_items = 4;
/// The items of `[/Separation name alternate tintTransform]`, a DeviceN's first ones too
/// (8.6.6.4, 8.6.6.5).
const tint_items = 4;
/// The most components a colour has: a DeviceN space's, its names held to this many
/// (the most a PDF's implementation limits give, annex C), as many as a function takes.
pub const components_max = function.values_max;
/// Lab's lightness L* at its most (8.6.5.4): white.
const lightness_most = 100;
/// Lab's a* and b* reach this far either way by default (8.6.5.4).
const lab_ab_reach = 100;

/// A space a colour's components are given in directly: the device spaces and those read as
/// them (ICC, the calibrated ones), and Lab.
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
        assert(as_space != .indexed);
        assert(as_space != .pattern);
        return as_space;
    }

    fn of_device(device: Device) Base {
        const base: Base = switch (device) {
            .gray => .gray,
            .rgb => .rgb,
            .cmyk => .cmyk,
            .lab => .lab,
        };
        assert(base != .tint);
        assert(base != .inks);
        assert(base.space().components() == device.components());
        return base;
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
        assert(count >= 1);
        assert(count <= components_max);
        return count;
    }

    /// The range component `index` of a picture's sample, or of an indexed table's entry, is
    /// decoded into by default (8.9.5.2, table 90; 8.6.6.3).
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

/// The work making a colour's gray in `space` takes past reading its components, for a
/// page's budget: a tint transform's; none for any other space.
pub fn work_of(space: Space) u32 {
    const work: u32 = switch (space) {
        .tint => |tint| tint.transform.work,
        .gray, .rgb, .cmyk, .lab, .inks, .indexed, .pattern => 0,
    };
    if (space != .tint) assert(work == 0);
    if (space == .tint) assert(work >= 1);
    return work;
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
    if (space == .pattern) assert(gray == pattern_gray);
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
        .rgb => decoded.luma(
            gray_of(channels[0]),
            gray_of(channels[1]),
            gray_of(channels[2]),
        ),
        .cmyk => decoded.cmyk_gray(.{
            light_left_by(channels[0]),
            light_left_by(channels[1]),
            light_left_by(channels[2]),
            light_left_by(channels[3]),
        }),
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
    return light_left_by(ink);
}

/// The light `ink`, from 0 to 1 of it, leaves of white paper, as the gray it shows as.
fn light_left_by(ink: f64) u8 {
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
    if (lum >= 1) assert(gray == 255);
    return gray;
}

/// The colour space a page's `/ColorSpace` resources name, or a device space by name,
/// what it reads read into `work`, the page's memory.
pub fn named(
    doc: *Document,
    work: std.mem.Allocator,
    spaces: *Spaces,
    resources: Dict,
    name_object: Object,
) pdf_document.Error!Space {
    const name = name_object.as_name() orelse return .gray;
    if (by_name(name)) |given_by_name| {
        assert(given_by_name != .indexed);
        assert(given_by_name != .tint);
        return given_by_name;
    }
    const named_spaces = try doc.dict_of(resources.get("ColorSpace")) orelse return .gray;
    return space_of(doc, work, spaces, named_spaces.get(name) orelse return .gray);
}

/// The colour spaces a page has read, by the object that gives each: its tint transform or
/// table is read into the page's memory once, however often the page names it.
pub const Spaces = std.AutoHashMapUnmanaged(SpaceKey, Space);

/// A space as the file gives it: an object by number, or an array in place by where the
/// document holds it, for as long as the page is drawn.
const SpaceKey = union(enum) {
    ref: u32,
    array: [*]const Object,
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
fn device_by_name(given: []const u8) ?Device {
    // ISO 32000-1, 8.9.7, table 94
    const name = inline_keys.space_name(given);
    if (eq(name, "DeviceGray") or eq(name, "CalGray")) return .gray;
    if (eq(name, "DeviceRGB") or eq(name, "CalRGB")) return .rgb;
    if (eq(name, "DeviceCMYK")) return .cmyk;
    if (eq(name, "Lab")) return .lab;
    return null;
}

/// The colour space `given` is, a reference to one or one in place: one by number or an
/// array read once a page (`Spaces`).
pub fn space_of(
    doc: *Document,
    work: std.mem.Allocator,
    spaces: *Spaces,
    given: Object,
) pdf_document.Error!Space {
    const object = try doc.deref(given);
    const key: SpaceKey = switch (given) {
        .ref => |ref| .{ .ref = ref.num },
        .array => |array| .{ .array = array.ptr },
        .null, .boolean, .integer, .real, .name, .string, .dict => {
            return read_space(doc, work, object);
        },
    };
    if (spaces.get(key)) |kept| return kept;
    const space = try read_space(doc, work, object);
    try spaces.put(work, key, space);
    assert(spaces.count() > 0);
    assert(spaces.contains(key));
    return space;
}

/// A colour space as an object: a name, or an array whose first item names its family.
fn read_space(doc: *Document, work: std.mem.Allocator, object: Object) pdf_document.Error!Space {
    if (object == .name) return by_name(object.name) orelse .gray;
    if (object != .array or object.array.len == 0) return .gray;
    const given = (try doc.deref(object.array[0])).as_name() orelse return .gray;
    // ISO 32000-1, 8.9.7, table 94
    const family = inline_keys.space_name(given);
    // ISO 32000-1, 8.6.6.2
    if (eq(family, "Pattern")) {
        if (object.array.len < 2) return .{ .pattern = null };
        return .{ .pattern = try base_of(doc, work, try doc.deref(object.array[1])) };
    }
    if (eq(family, "Indexed")) {
        if (object.array.len < indexed_items) return .gray;
        const base = try base_of(doc, work, try doc.deref(object.array[1])) orelse return .gray;
        const space = try indexed(doc, work, base, object.array);
        assert(space == .gray or space == .indexed);
        return space;
    }
    const base = try base_of(doc, work, object) orelse return .gray;
    return base.space();
}

/// The space an indexed one, or an uncoloured pattern's colour, is given in: null for one
/// that can't be, another indexed space or a pattern among them.
fn base_of(doc: *Document, work: std.mem.Allocator, object: Object) pdf_document.Error!?Base {
    if (object == .name) return Base.of_device(device_by_name(object.name) orelse return null);
    if (object != .array or object.array.len == 0) return null;
    const family = (try doc.deref(object.array[0])).as_name() orelse return null;
    if (device_by_name(family)) |device| return Base.of_device(device);
    if (eq(family, "ICCBased") and object.array.len >= 2) {
        return Base.of_device(try icc(doc, work, object.array[1]));
    }
    if (eq(family, "Separation")) {
        if (object.array.len < tint_items) return .{ .inks = 1 };
        return try tint_of(doc, work, 1, object.array[2], object.array[3]);
    }
    if (eq(family, "DeviceN") and object.array.len >= 2) {
        const names = try doc.deref(object.array[1]);
        if (names != .array) return .{ .inks = 1 };
        const given: u8 = @intCast(@min(names.array.len, components_max));
        const count = @max(given, 1);
        assert(count >= 1);
        assert(count <= components_max);
        if (object.array.len < tint_items) return .{ .inks = count };
        return try tint_of(doc, work, count, object.array[2], object.array[3]);
    }
    return null;
}

/// A separation or DeviceN of `count` tints, mapped by its transform into its alternate
/// space, or taken as inks on white where the two can't be read or don't fit.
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
    assert(transform.inputs == count);
    assert(transform.outputs >= alternate.components());
    const tint = try work.create(Tint);
    tint.* = .{ .count = count, .transform = transform, .alternate = alternate };
    return .{ .tint = tint };
}

/// A separation's or DeviceN's alternate space (8.6.6.4): a device space, a calibrated
/// one taken as it, Lab, or ICC by its components; null for any other.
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
    const device: Device = if (components == 1) .gray else if (components == 4) .cmyk else .rgb;
    assert(device != .lab);
    assert(device.components() == 1 or device.components() == 3 or device.components() == 4);
    return device;
}

/// `[/Indexed base hival lookup]`: each index's gray from its colour in `base`, its
/// components a byte each in the lookup table, each spanning its component's range.
fn indexed(
    doc: *Document,
    work: std.mem.Allocator,
    base: Base,
    array: []const Object,
) pdf_document.Error!Space {
    assert(array.len >= indexed_items);
    const space = base.space();
    const per = space.components();
    assert(per <= components_max);
    const hival = (try doc.deref(array[2])).number() orelse return .gray;
    const lookup = try doc.deref(array[3]);
    var bytes: []const u8 = "";
    if (lookup == .string) bytes = lookup.string;
    if (array[3] == .ref) {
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
    const black_ink = [_]Object{
        .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 1 },
    };
    try std.testing.expectEqual(@as(u8, 0), of(.cmyk, &black_ink));
    try std.testing.expectEqual(@as(u8, 0), of(.{ .inks = 1 }, &one));
    try std.testing.expectEqual(@as(u8, pattern_gray), of(.{ .pattern = null }, &one));
}

test "an RGB colour, and a CMYK one, is the gray a picture's pixel of it is" {
    const red = [_]Object{ .{ .integer = 1 }, .{ .integer = 0 }, .{ .integer = 0 } };
    try std.testing.expectEqual(@as(u8, 76), of(.rgb, &red));
    try std.testing.expectEqual(decoded.luma(255, 0, 0), of(.rgb, &red));
    const half_inks: [4]Object = @splat(.{ .real = 0.5 });
    try std.testing.expectEqual(@as(u8, 64), of(.cmyk, &half_inks));
    try std.testing.expectEqual(decoded.cmyk_gray(@splat(128)), of(.cmyk, &half_inks));
}

test "every ink of a DeviceN shows, its last as its first" {
    const sixth = [_]Object{
        .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 0 },
        .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 1 },
    };
    try std.testing.expectEqual(@as(u8, 0), of(.{ .inks = 6 }, &sixth));
}

test "a Lab colour is its lightness alone, whatever its hue" {
    const mid_gray = [_]Object{ .{ .integer = 50 }, .{ .integer = 0 }, .{ .integer = 0 } };
    const hued = [_]Object{ .{ .integer = 50 }, .{ .integer = 80 }, .{ .integer = -30 } };
    try std.testing.expectEqual(@as(u8, 128), of(.lab, &mid_gray));
    try std.testing.expectEqual(@as(u8, 128), of(.lab, &hued));
}

test "an indexed space built on itself, on one built on it, or on a pattern is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog >>",
        "[/Indexed 2 0 R 255 <00>]",
        "[/Indexed 4 0 R 255 <00>]",
        "[/Indexed 3 0 R 255 <00>]",
        "[/Indexed /Pattern 0 <00>]",
        "[/Indexed /DeviceGray 1 <00ff>]",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    const on_itself = 2;
    const on_each_other = [2]u32{ 3, 4 };
    const on_a_pattern = 5;
    for ([_]u32{ on_itself, on_each_other[0], on_each_other[1], on_a_pattern }) |num| {
        const object = try doc.value(.{ .num = num, .gen = 0 });
        try std.testing.expectEqual(Space.gray, try read_space(&doc, alloc, object));
    }
    const on_gray = 6;
    const space = try read_space(&doc, alloc, try doc.value(.{ .num = on_gray, .gen = 0 }));
    try std.testing.expectEqual(@as(u8, 255), space.indexed[1]);
}

test "an inline picture's indexed space abbreviated, its base too, reads its table" {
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

test "an index past the end of its table's data is black" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog >>",
        "[/Indexed /DeviceGray 2 <80ff>]",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    const space = try read_space(&doc, alloc, try doc.value(.{ .num = 2, .gen = 0 }));
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0xff, 0 }, space.indexed[0..3]);
}

test "a DeviceN without a transform is as many inks as it names, one for none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog >>",
        "[/DeviceN [/A /B]]",
        "[/DeviceN []]",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    const two = try read_space(&doc, alloc, try doc.value(.{ .num = 2, .gen = 0 }));
    try std.testing.expectEqual(Space{ .inks = 2 }, two);
    const none = try read_space(&doc, alloc, try doc.value(.{ .num = 3, .gen = 0 }));
    try std.testing.expectEqual(Space{ .inks = 1 }, none);
}

test "a separation's tint goes through its transform, and an indexed Lab's table spans L*" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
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
    const full_tint = [_]Object{.{ .integer = 1 }};
    const half_cyan = decoded.cmyk_gray(.{ 128, 255, 255, 255 });
    try std.testing.expectEqual(half_cyan, of(separation, &full_tint));
    try std.testing.expectEqual(half_cyan, initial(separation));
    const lab = try read_space(&doc, alloc, try doc.value(.{ .num = 3, .gen = 0 }));
    try std.testing.expectEqual(@as(u8, 255), lab.indexed[0]);
    try std.testing.expectEqual(@as(u8, 128), lab.indexed[1]);
    const device_n = try read_space(&doc, alloc, try doc.value(.{ .num = 4, .gen = 0 }));
    const quarter_of_the_first = [_]Object{ .{ .real = 0.25 }, .{ .integer = 1 } };
    try std.testing.expectEqual(@as(u8, 191), of(device_n, &quarter_of_the_first));
}
