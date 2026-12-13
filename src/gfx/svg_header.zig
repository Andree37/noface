//! An SVG picture known by its root and its size read from it, without drawing it: the
//! first element an `svg` (SVG 1.1 Second Edition, 5.1.2, its namespace prefix aside),
//! its `width` and `height` (5.1.2, 7.10), its `viewBox` (7.7) and its
//! `preserveAspectRatio` (7.8). Its size is what it's laid out at, as a picture's is,
//! in CSS pixels (a user unit, 7.10): its own width and height where both are lengths
//! of their own, one of them with the shape its view box gives where only one is, else
//! the view box's, else the size CSS gives a replaced element with none (CSS 2.1,
//! 10.3.2: 300 by 150). Like a JPEG's or PNG's header (picture_header.zig) it reaches
//! nothing of the system, so the EPUB reader lays an SVG out exactly as it's drawn
//! (render/svg.zig, which reads its viewport here too).
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");
const numbers = @import("svg_numbers.zig");
const rows = @import("rows.zig");
const side_max = @import("decoded.zig").side_max;

pub const Size = rows.Size;
pub const Length = numbers.Length;

/// The size CSS gives a replaced element that says none of its own (CSS 2.1, 10.3.2
/// and 10.6.2: 300 pixels wide, or as large as fits a 2:1 box when only its shape is
/// known).
const default_width = 300;
const default_height = 150;

comptime {
    assert(default_width == 2 * default_height);
    assert(default_width < side_max);
}

/// A view box (7.7): the rectangle of user space the viewport shows, both sides more
/// than none.
pub const ViewBox = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
};

/// How a view box is placed in its viewport along one side (7.8, `xMin`, `xMid`,
/// `xMax` and the `y` alike).
pub const Align = enum { min, mid, max };

/// `preserveAspectRatio` (7.8): stretched to fill (`none`), or scaled alike both ways,
/// to fit (`meet`) or to cover (`slice`) the viewport, placed as its alignments say.
pub const Fit = struct {
    stretch: bool = false,
    x: Align = .mid,
    y: Align = .mid,
    slice: bool = false,
};

/// A view box through its fit into a viewport: scaled, then moved (7.8).
pub const Placement = struct {
    scale_x: f32,
    scale_y: f32,
    move_x: f32,
    move_y: f32,
};

/// What the root element says of the picture's viewport.
pub const Root = struct {
    width: ?Length,
    height: ?Length,
    view_box: ?ViewBox,
    fit: Fit,
};

/// Whether `data` is an SVG: its first element `svg`, after anything the XML
/// declaration, a doctype, comments, processing instructions and white space make.
pub fn is_svg(data: []const u8) bool {
    var t: xml.Tokenizer = .{ .data = without_mark(data) };
    return first_svg(&t) != null;
}

/// The root element's viewport: null when `data` isn't an SVG, or its root's tag
/// doesn't end within it.
pub fn root(data: []const u8) ?Root {
    var t: xml.Tokenizer = .{ .data = without_mark(data) };
    const tag = first_svg(&t) orelse return null;
    return root_of(tag.attributes);
}

/// The viewport an `svg` element's `attributes` give.
pub fn root_of(attributes: []const u8) Root {
    const width = length_attribute(attributes, "width");
    const height = length_attribute(attributes, "height");
    const said = xml.attribute(attributes, "viewBox");
    const fit_said = xml.attribute(attributes, "preserveAspectRatio");
    const found: Root = .{
        .width = width,
        .height = height,
        .view_box = if (said) |text| view_box_of(text) else null,
        .fit = if (fit_said) |text| fit_of(text) else .{},
    };
    if (found.view_box) |box| assert(box.width > 0);
    if (found.view_box) |box| assert(box.height > 0);
    return found;
}

/// The picture's size, its root's, in whole CSS pixels, at least one each way and no
/// more than a picture's side: null when `data` isn't an SVG, or may be one whose root
/// goes on past it.
pub fn size(data: []const u8) ?Size {
    const found = root(data) orelse return null;
    const own = size_of(&found);
    assert(own.width > 0);
    assert(own.height > 0);
    return own;
}

/// The size `found` says, as `size` gives it.
pub fn size_of(found: *const Root) Size {
    const font = numbers.font_size_default;
    // A percentage is of a viewport around it, which a picture laid out alone hasn't
    const width = if (found.width) |w| if (w.absolute()) w.px(font, 0) else null else null;
    const height = if (found.height) |h| if (h.absolute()) h.px(font, 0) else null else null;
    var shape: f32 = @as(f32, default_width) / default_height;
    if (found.view_box) |box| shape = box.width / box.height;
    assert(shape > 0);
    var sides: [2]f32 = .{ default_width, default_height };
    if (found.view_box) |box| sides = .{ box.width, box.height };
    if (width) |w| sides = .{ w, w / shape };
    if (height) |h| sides = .{ h * shape, h };
    if (width != null and height != null) sides = .{ width.?, height.? };
    const own: Size = .{ .width = whole_side(sides[0]), .height = whole_side(sides[1]) };
    assert(own.width > 0);
    return own;
}

/// A side in whole pixels: from one to a picture's most, a side of none or less, or no
/// number, one.
fn whole_side(side: f32) u32 {
    if (!(side >= 1)) return 1;
    const most: f32 = side_max;
    if (side >= most) return side_max;
    const whole: u32 = @intFromFloat(@round(side));
    assert(whole >= 1);
    assert(whole <= side_max);
    return whole;
}

/// A view box as written (7.7: four numbers, its width and height more than none);
/// null for anything else, which leaves the element without one.
// Assertions: it reads the file's own attribute, which may hold anything.
fn view_box_of(text: []const u8) ?ViewBox {
    var s: numbers.Scanner = .{ .text = text };
    var values: [4]f32 = undefined;
    for (&values, 0..) |*value, index| {
        if (index > 0) s.skip_separator();
        value.* = s.number() orelse return null;
    }
    if (!s.done()) return null;
    for (values) |value| {
        if (!std.math.isFinite(value)) return null; // A number past what a float holds
    }
    if (!(values[2] > 0) or !(values[3] > 0)) return null;
    // A shape its sides give: one so long and thin its ratio is no number is none
    const shape = values[2] / values[3];
    if (!(shape > 0) or !std.math.isFinite(shape)) return null;
    return .{ .x = values[0], .y = values[1], .width = values[2], .height = values[3] };
}

/// `preserveAspectRatio` as written (7.8: `defer` passed over, an alignment, then
/// `meet` or `slice`); the default, `xMidYMid meet`, for what isn't one.
// Assertions: it reads the file's own attribute, which may hold anything.
pub fn fit_of(text: []const u8) Fit {
    var words = std.mem.tokenizeAny(u8, text, xml.whitespace);
    var first = words.next() orelse return .{};
    if (std.mem.eql(u8, first, "defer")) first = words.next() orelse return .{};
    var fit: Fit = .{};
    if (std.mem.eql(u8, first, "none")) {
        fit.stretch = true;
    } else {
        const aligned = alignments_of(first) orelse return .{};
        fit.x = aligned[0];
        fit.y = aligned[1];
    }
    if (words.next()) |scaling| {
        fit.slice = std.mem.eql(u8, scaling, "slice");
        if (!fit.slice and !std.mem.eql(u8, scaling, "meet")) return .{};
    }
    if (words.next() != null) return .{};
    return fit;
}

/// "xMinYMax" and the like: the two alignments; null for any other word.
// Assertions: it reads the file's own attribute, which may hold anything.
fn alignments_of(word: []const u8) ?[2]Align {
    const names = [_][]const u8{ "Min", "Mid", "Max" };
    if (word.len != "xMinYMin".len) return null;
    if (word[0] != 'x' or word[4] != 'Y') return null;
    var aligned: [2]Align = undefined;
    for ([_][]const u8{ word[1..4], word[5..8] }, &aligned) |name, *side| {
        const index = for (names, 0..) |known, at| {
            if (std.mem.eql(u8, name, known)) break at;
        } else return null;
        side.* = @fromBackingInt(@intCast(index));
    }
    return aligned;
}

/// The view box placed in a viewport `width` by `height` as `fit` says (7.8): its
/// scale each way and the move after it.
pub fn placement(box: ViewBox, fit: Fit, width: f32, height: f32) Placement {
    assert(box.width > 0);
    assert(box.height > 0);
    var scale_x = width / box.width;
    var scale_y = height / box.height;
    if (!fit.stretch) {
        const scale = if (fit.slice) @max(scale_x, scale_y) else @min(scale_x, scale_y);
        scale_x = scale;
        scale_y = scale;
    }
    const placed: Placement = .{
        .scale_x = scale_x,
        .scale_y = scale_y,
        .move_x = aligned_move(fit.x, width, box.width * scale_x) - box.x * scale_x,
        .move_y = aligned_move(fit.y, height, box.height * scale_y) - box.y * scale_y,
    };
    // Scaled alike both ways, unless stretched; NaN for no viewport's size is no number
    if (!fit.stretch) assert(placed.scale_x == placed.scale_y or std.math.isNan(scale_x));
    return placed;
}

/// How far a span `used` long moves to sit in a span `whole` long as `side` says.
fn aligned_move(side: Align, whole: f32, used: f32) f32 {
    return switch (side) {
        .min => 0,
        .mid => (whole - used) / 2,
        .max => whole - used,
    };
}

/// A length attribute's value, null when it's missing or isn't one.
fn length_attribute(attributes: []const u8, name: []const u8) ?Length {
    const text = xml.attribute(attributes, name) orelse return null;
    return numbers.length_of(text);
}

/// `data` past a UTF-8 byte order mark, if it starts with one.
fn without_mark(data: []const u8) []const u8 {
    const mark = "\xef\xbb\xbf";
    if (std.mem.startsWith(u8, data, mark)) return data[mark.len..];
    return data;
}

/// The first element's tag when it's an `svg`: null when another comes first, text
/// other than white space does, or no tag ends.
// Assertions: it reads the file's own markup, which may hold anything.
fn first_svg(t: *xml.Tokenizer) ?xml.Tag {
    // Bounded: each token moves on through the data
    while (t.next()) |token| switch (token) {
        .text => |text| {
            for (text) |byte| if (!xml.is_space(byte)) return null;
        },
        .open => |tag| return if (std.mem.eql(u8, tag.name, "svg")) tag else null,
        .close => return null,
    };
    return null;
}

test "an SVG is known by its first element, after what XML puts before it" {
    try std.testing.expect(is_svg("<svg/>"));
    const lead = "\xef\xbb\xbf<?xml version=\"1.0\"?>\n<!-- made -->\n<!DOCTYPE svg>\n";
    try std.testing.expect(is_svg(lead ++ "<svg:svg xmlns:svg=\"x\">"));
    try std.testing.expect(!is_svg("<html><svg/></html>"));
    try std.testing.expect(!is_svg("text <svg/>"));
    try std.testing.expect(!is_svg("\x89PNG\r\n"));
    try std.testing.expect(!is_svg("<svg width='1'")); // Its tag never ends: not known yet
}

test "a picture's size comes from its width and height, its view box's shape, or CSS's" {
    const Case = struct { svg: []const u8, width: u32, height: u32 };
    const cases = [_]Case{
        .{ .svg = "<svg width='200' height='100'>", .width = 200, .height = 100 },
        .{ .svg = "<svg width='1in' height='72pt'>", .width = 96, .height = 96 },
        .{ .svg = "<svg width='400' viewBox='0 0 40 10'>", .width = 400, .height = 100 },
        .{ .svg = "<svg height='50' viewBox='0,0,40,10'>", .width = 200, .height = 50 },
        .{
            .svg = "<svg width='100%' viewBox='0 0 46296.26 40689.13'>",
            .width = 46296,
            .height = 40689,
        },
        .{ .svg = "<svg>", .width = 300, .height = 150 },
        .{ .svg = "<svg width='0' height='-3'>", .width = 1, .height = 1 },
        .{ .svg = "<svg viewBox='0 0 0 10'>", .width = 300, .height = 150 }, // No view box
        .{ .svg = "<svg width='1e30' height='5'>", .width = side_max, .height = 5 },
    };
    for (cases) |case| {
        const found = size(case.svg).?;
        try std.testing.expectEqual(Size{ .width = case.width, .height = case.height }, found);
    }
    try std.testing.expect(size("<html>") == null);
}

test "a view box is placed in its viewport as preserveAspectRatio says" {
    const box: ViewBox = .{ .x = 10, .y = 0, .width = 100, .height = 50 };
    // Meet, centred: scaled by the smaller, the rest shared out
    const meet = placement(box, fit_of("xMidYMid meet"), 200, 200);
    try std.testing.expectEqual(@as(f32, 2), meet.scale_x);
    try std.testing.expectEqual(@as(f32, 2), meet.scale_y);
    try std.testing.expectEqual(@as(f32, -20), meet.move_x);
    try std.testing.expectEqual(@as(f32, 50), meet.move_y);
    const slice = placement(box, fit_of("defer xMaxYMin slice"), 200, 200);
    try std.testing.expectEqual(@as(f32, 4), slice.scale_x);
    try std.testing.expectEqual(@as(f32, -240), slice.move_x);
    try std.testing.expectEqual(@as(f32, 0), slice.move_y);
    const stretched = placement(box, fit_of("none"), 200, 200);
    try std.testing.expectEqual(@as(f32, 4), stretched.scale_y);
    try std.testing.expectEqual(Fit{}, fit_of("xMidYMax wrong"));
    try std.testing.expectEqual(Fit{}, fit_of("bogus"));
    try std.testing.expect(view_box_of("0 0 10") == null);
    try std.testing.expect(view_box_of("0 0 10 10 10") == null);
}
