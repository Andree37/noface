//! An SVG element's style (SVG 1.1 Second Edition, 6): the properties noface draws by, as
//! its attributes, the style sheets' rules (read by text/css.zig) and its parent give them.
//! Colours are made gray as a PDF's RGB colours are (color.zig), so a colour and a picture's
//! pixel of it are the one gray.
const std = @import("std");
const assert = std.debug.assert;
const css = @import("../text/css.zig");
const xml = @import("../base/xml.zig");
const numbers = @import("../gfx/svg_numbers.zig");
const Budget = @import("../gfx/work_budget.zig").Budget;
const path_mod = @import("path.zig");
const color = @import("color.zig");
const raster = @import("../gfx/raster.zig");
const text_font = @import("../pdf/text_font.zig");

/// The most rules one source of them gives (`Sheet.source_begun`), each selector of a
/// group one: those past it are passed over. More than a drawing program writes.
const rules_max = 256;
/// Where an SVG's rules come from at most: the chapter it's written into, and its own
/// `<style>` elements.
const sources_max = 2;
/// The work reading a byte of a style sheet takes, and one of a rule's declarations, for
/// each element it matches.
const declaration_byte_work = 120;
/// The work a rule matched to an element takes, or to one it's in.
pub const rule_work = 300;
/// The most a dash array holds (path.zig's), its lengths given twice over when it has
/// an odd count (SVG 1.1, 11.4).
const dash_given_max = path_mod.dash_max / 2;
/// The miter limit an element starts with (11.4, `stroke-miterlimit`).
const miter_limit_initial = 4;
comptime {
    assert(dash_given_max * 2 <= path_mod.dash_max);
}

/// The properties read: each named as CSS and a presentation attribute name it.
const Property = enum {
    fill,
    fill_opacity,
    fill_rule,
    stroke,
    stroke_width,
    stroke_opacity,
    stroke_linecap,
    stroke_linejoin,
    stroke_miterlimit,
    stroke_dasharray,
    stroke_dashoffset,
    opacity,
    color,
    display,
    visibility,
    font_family,
    font_size,
    font_weight,
    font_style,
    text_anchor,
    clip_path,
    clip_rule,
    stop_color,
    stop_opacity,
};

const property_count = std.enums.values(Property).len;

/// Each property's name, in `Property`'s order: its enum's name with dashes.
const property_names: [property_count][]const u8 = names: {
    var names: [property_count][]const u8 = undefined;
    for (std.enums.values(Property), &names) |property, *name| {
        const tag = @tagName(property);
        var dashed: [tag.len]u8 = tag[0..tag.len].*;
        for (&dashed) |*byte| {
            if (byte.* == '_') byte.* = '-';
        }
        const kept = dashed;
        name.* = &kept;
    }
    break :names names;
};

/// A colour as a gray (0 black, 255 white), and how opaque it's given (`rgba`, or
/// `transparent`'s none).
pub const Color = struct {
    gray: u8,
    alpha: f32 = 1,
};

pub const black: Color = .{ .gray = 0 };

/// What a shape is filled or stroked with (11.2): nothing, a colour, or a paint server
/// named by its id (`url(#id)`), with the colour to use when it can't be found.
pub const Painting = union(enum) {
    none,
    color: Color,
    server: struct { id: []const u8, fallback: ?Color },
};

/// The family a `font-family` comes to among the faces noface has (stand_in.zig).
pub const Family = text_font.Family;

/// How a text chunk sits on its start (10.9.1, `text-anchor`).
const Anchor = enum { start, middle, end };

/// An element's style, computed: each property as it's drawn by.
pub const Style = struct {
    fill: Painting = .{ .color = black },
    fill_opacity: f32 = 1,
    fill_rule: raster.Rule = .nonzero,
    stroke: Painting = .none,
    /// In user units.
    stroke_width: f32 = 1,
    stroke_opacity: f32 = 1,
    cap: path_mod.Cap = .butt,
    join: path_mod.Join = .miter,
    miter_limit: f32 = miter_limit_initial,
    dashes: [path_mod.dash_max]f32 = @splat(0),
    dash_count: u32 = 0,
    dash_offset: f32 = 0,
    opacity: f32 = 1,
    color: Color = black,
    /// `display: none` (not inherited): the element and its children aren't drawn.
    displayed: bool = true,
    /// `visibility` other than `visible`: the element isn't painted, though a child
    /// that's visible again is (11.5).
    visible: bool = true,
    family: Family = .sans,
    /// In user units.
    font_size: f32 = numbers.font_size_default,
    bold: bool = false,
    italic: bool = false,
    anchor: Anchor = .start,
    /// The clip path's id (`url(#id)`, 14.3.5), not inherited.
    clip_path: ?[]const u8 = null,
    clip_rule: raster.Rule = .nonzero,
    stop_color: Color = black,
    stop_opacity: f32 = 1,

    /// The style an element starts with in one styled `parent`: what's inherited (6.15), or
    /// `declared` to `inherit`, and the rest initial.
    fn inherit(parent: *const Style, declared: *const Declared) Style {
        var style = parent.*;
        const initial: Style = .{};
        if (!declared.inherits(.opacity)) style.opacity = initial.opacity;
        if (!declared.inherits(.display)) style.displayed = initial.displayed;
        if (!declared.inherits(.clip_path)) style.clip_path = initial.clip_path;
        if (!declared.inherits(.stop_color)) style.stop_color = initial.stop_color;
        if (!declared.inherits(.stop_opacity)) style.stop_opacity = initial.stop_opacity;
        assert(style.fill_rule == parent.fill_rule);
        assert(style.anchor == parent.anchor);
        return style;
    }
};

/// The size percentages of a length are taken against (7.10): the viewport's.
pub const Viewport = struct {
    width: f32,
    height: f32,

    /// The viewport's normalized diagonal (7.10): what a length neither across nor down,
    /// as a stroke's width, takes its percentage of.
    pub fn diagonal(viewport: Viewport) f32 {
        const sum = viewport.width * viewport.width + viewport.height * viewport.height;
        return @sqrt(sum / 2);
    }
};

/// The most names kept of a document's elements: past them any rule may be for one.
const names_max = 1 << 14;

/// The types, classes and ids of a document's elements, by which rules that pick none of
/// them are told: most of a chapter's, whose sheets are written for its text.
pub const Names = struct {
    hashed: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// There are more than are kept.
    more: bool = false,

    const Kind = enum(u8) { type, class, id };

    pub fn add(
        names: *Names,
        alloc: std.mem.Allocator,
        element: *const css.Element,
    ) error{OutOfMemory}!void {
        assert(element.name.len > 0);
        assert(names.hashed.count() <= names_max);
        try names.add_one(alloc, .type, element.name);
        if (element.id) |id| try names.add_one(alloc, .id, id);
        var classes = std.mem.tokenizeAny(u8, element.classes, css.whitespace);
        while (classes.next()) |class| try names.add_one(alloc, .class, class);
    }

    fn add_one(
        names: *Names,
        alloc: std.mem.Allocator,
        kind: Kind,
        name: []const u8,
    ) error{OutOfMemory}!void {
        if (names.more) return;
        const slot = try names.hashed.getOrPut(alloc, print(kind, name));
        assert(names.hashed.count() > 0);
        names.more = !slot.found_existing and names.hashed.count() == names_max;
    }

    /// Whether an element here may be one `subject` selects: none is when a name it asks
    /// for is none's.
    fn may_have(names: *const Names, subject: *const css.Simple) bool {
        assert(names.hashed.count() <= names_max);
        if (names.more) return true;
        if (subject.name) |name| if (!names.has(.type, name)) return false;
        if (subject.id) |id| if (!names.has(.id, id)) return false;
        for (subject.classes[0..subject.class_count]) |class| {
            if (!names.has(.class, class)) return false;
        }
        return true;
    }

    fn has(names: *const Names, kind: Kind, name: []const u8) bool {
        assert(!names.more);
        return names.hashed.contains(print(kind, name));
    }

    fn print(kind: Kind, name: []const u8) u64 {
        return std.hash.Wyhash.hash(@backingInt(kind), name);
    }
};

/// The rules of a document's style sheets, in the order they're written, source after
/// source, each source with room of its own (`rules_max`).
pub const Sheet = struct {
    /// Each rule's, as `declarations` are.
    selectors: [rules_max * sources_max]css.Selector = undefined,
    declarations: [rules_max * sources_max][]const u8 = undefined,
    count: u32 = 0,
    /// The order they apply in, once they're all there (`settle`).
    order: [rules_max * sources_max]u32 = undefined,
    ordered: u32 = 0,
    /// Whether what an element is in decides any of them.
    nested: bool = false,
    /// The rules held before those past the source being read are passed over.
    count_most: u32 = 0,

    /// The rules added from here on come from the next source.
    pub fn source_begun(sheet: *Sheet) void {
        assert(sheet.count <= sheet.count_most);
        sheet.count_most = sheet.count + rules_max;
        assert(sheet.count_most <= sheet.selectors.len);
    }

    /// The rules in a style sheet's `text` for elements that may have `names`, added after
    /// those before; none once `budget` can't pay for reading it.
    pub fn add(sheet: *Sheet, text: []const u8, names: *const Names, budget: *Budget) void {
        assert(sheet.count_most > 0);
        assert(sheet.count <= sheet.count_most);
        if (!budget.spend(@as(u64, text.len) * declaration_byte_work)) return;
        var groups: css.Groups = .of(text);
        while (groups.next()) |group| sheet.add_group(&group, names);
        assert(sheet.count <= sheet.count_most);
    }

    /// The sheet is whole: its rules may match elements.
    pub fn settle(sheet: *Sheet) void {
        assert(sheet.count <= sheet.count_most);
        css.sort(sheet.selectors[0..sheet.count], sheet.order[0..sheet.count]);
        sheet.ordered = sheet.count;
        assert(sheet.ordered <= sheet.order.len);
    }

    /// The rules of `group`, one a selector, as far as the source's room goes: none when it
    /// declares nothing noface draws by.
    fn add_group(sheet: *Sheet, group: *const css.Group, names: *const Names) void {
        if (sheet.count == sheet.count_most) return;
        var read: Declared = .{};
        read.from_text(group.declarations);
        if (!read.any()) return;
        var selectors = group.each();
        while (selectors.next()) |selector| {
            if (sheet.count == sheet.count_most) return;
            if (!names.may_have(&selector.subject)) continue;
            sheet.selectors[sheet.count] = selector;
            sheet.declarations[sheet.count] = group.declarations;
            if (selector.nested()) sheet.nested = true;
            sheet.count += 1;
        }
        assert(sheet.count <= sheet.count_most);
    }
};

/// The declared value of each property an element sets: by its presentation attributes, the
/// sheet's rules and its `style` attribute, in the order of CSS 2.1, 6.4.1.
pub const Declared = struct {
    values: [property_count]?[]const u8 = @splat(null),
    /// Those whose value is important.
    important: std.EnumSet(Property) = .empty,

    /// `element`'s, in `ancestors`, the outermost first, the rules that match it charged to
    /// `budget` as they're read: none more once it's spent.
    pub fn of(
        element: css.Element,
        ancestors: []const css.Element,
        sheet: *const Sheet,
        budget: *Budget,
    ) Declared {
        assert(sheet.count <= sheet.selectors.len);
        var declared: Declared = .{};
        for (std.enums.values(Property)) |property| {
            const name = property_names[@backingInt(property)];
            declared.set(property, xml.attribute(element.attributes, name) orelse "", false);
        }
        declared.from_rules(element, ancestors, sheet, budget);
        if (xml.attribute(element.attributes, "style")) |style| declared.from_text(style);
        assert(declared.values.len == property_count);
        return declared;
    }

    /// The matching rules' declarations, from the least specific, the later of two alike
    /// after the earlier.
    fn from_rules(
        declared: *Declared,
        element: css.Element,
        ancestors: []const css.Element,
        sheet: *const Sheet,
        budget: *Budget,
    ) void {
        assert(sheet.count <= sheet.selectors.len);
        assert(sheet.ordered == sheet.count);
        var matching: css.Matching = .{
            .selectors = sheet.selectors[0..sheet.count],
            .order = sheet.order[0..sheet.count],
            .element = &element,
            .ancestors = ancestors,
            .work_left = std.math.lossyCast(u32, budget.left / rule_work),
        };
        const work = matching.work_left;
        while (matching.next()) |index| {
            const text = sheet.declarations[index];
            if (!budget.spend(@as(u64, text.len) * declaration_byte_work)) return;
            declared.from_text(text);
        }
        _ = budget.spend(@as(u64, work - matching.work_left) * rule_work);
    }

    /// Whether any property is declared.
    fn any(declared: *const Declared) bool {
        for (declared.values) |value| if (value != null) return true;
        return false;
    }

    /// `text`'s declarations (`name: value; ...`), each over what was declared before, but
    /// what's important only under what is too.
    fn from_text(declared: *Declared, text: []const u8) void {
        var declarations: css.Declarations = .{ .text = text };
        while (declarations.next()) |declaration| {
            const property = property_named(declaration.name) orelse continue;
            declared.set(property, declaration.value, declaration.important);
        }
    }

    /// Declares `property` to be `value`, when it's a value of it (CSS 2.1, 4.2): over an
    /// important one only when `important` too.
    fn set(declared: *Declared, property: Property, value: []const u8, important: bool) void {
        const written = std.mem.trim(u8, value, css.whitespace);
        if (!is_value(property, written)) return;
        if (!important and declared.important.contains(property)) return;
        declared.values[@backingInt(property)] = written;
        declared.important.setPresent(property, important);
        assert(written.len > 0);
        assert(declared.important.contains(property) == important);
    }

    /// The value declared for `property`: null for none, or for `inherit` (6.15), which
    /// keeps the parent's (`Style.inherit`).
    fn get(declared: *const Declared, property: Property) ?[]const u8 {
        if (declared.inherits(property)) return null;
        return declared.values[@backingInt(property)];
    }

    fn inherits(declared: *const Declared, property: Property) bool {
        const value = declared.values[@backingInt(property)] orelse return false;
        return std.mem.eql(u8, value, "inherit");
    }
};

fn property_named(name: []const u8) ?Property {
    for (property_names, 0..) |known, index| {
        if (std.ascii.eqlIgnoreCase(known, name)) return @fromBackingInt(@intCast(index));
    }
    return null;
}

/// Whether `value` is one `property` has, as the readers below take it, or `inherit`.
fn is_value(property: Property, value: []const u8) bool {
    if (value.len == 0) return false;
    if (std.mem.eql(u8, value, "inherit")) return true;
    return switch (property) {
        .fill, .stroke => painting_of(value, black) != null,
        .color, .stop_color => color_of(value, black) != null,
        .fill_opacity, .stroke_opacity, .opacity, .stop_opacity => unit_of(value) != null,
        .fill_rule, .clip_rule => rule_of(value) != null,
        .stroke_width, .stroke_dashoffset => numbers.length_of(value) != null,
        .stroke_linecap => cap_of(value) != null,
        .stroke_linejoin => join_of(value) != null,
        .stroke_miterlimit => miter_limit_of(value) != null,
        .stroke_dasharray => is_dash_array(value),
        .visibility => is_word(value, &.{ "visible", "hidden", "collapse" }),
        .font_size => numbers.length_of(value) != null or is_word(value, &font_size_words),
        .font_weight => numbers.number_of(value) != null or is_word(value, &font_weight_words),
        .font_style => is_word(value, &.{ "normal", "italic", "oblique" }),
        .text_anchor => anchor_of(value) != null,
        .clip_path => url_id(value) != null or is_word(value, &.{"none"}),
        .display, .font_family => true,
    };
}

const font_weight_words = [_][]const u8{ "normal", "bold", "bolder", "lighter" };
const font_size_words = [_][]const u8{
    "xx-small", "x-small",  "small",   "medium", "large",
    "x-large",  "xx-large", "smaller", "larger",
};

fn is_word(value: []const u8, words: []const []const u8) bool {
    for (words) |word| if (std.mem.eql(u8, value, word)) return true;
    return false;
}

/// The style of an element whose parent is styled `parent`, as `declared` says, its
/// lengths' percentages of `viewport`.
pub fn computed(parent: *const Style, declared: *const Declared, viewport: Viewport) Style {
    var style = Style.inherit(parent, declared);
    if (declared.get(.color)) |value| {
        style.color = color_of(value, parent.color).?;
    }
    fonts_of(&style, parent, declared);
    paints_of(&style, declared);
    lines_of(&style, declared, viewport);
    if (declared.get(.opacity)) |value| style.opacity = unit_of(value).?;
    if (declared.get(.display)) |value| style.displayed = !std.mem.eql(u8, value, "none");
    if (declared.get(.visibility)) |value| style.visible = std.mem.eql(u8, value, "visible");
    if (declared.get(.clip_path)) |value| style.clip_path = url_id(value);
    if (declared.get(.clip_rule)) |value| style.clip_rule = rule_of(value).?;
    if (declared.get(.stop_color)) |value| {
        style.stop_color = color_of(value, style.color).?;
    }
    if (declared.get(.stop_opacity)) |value| style.stop_opacity = unit_of(value).?;
    assert(style.opacity >= 0);
    assert(style.opacity <= 1);
    return style;
}

fn paints_of(style: *Style, declared: *const Declared) void {
    if (declared.get(.fill)) |value| style.fill = painting_of(value, style.color).?;
    if (declared.get(.stroke)) |value| {
        style.stroke = painting_of(value, style.color).?;
    }
    if (declared.get(.fill_opacity)) |value| style.fill_opacity = unit_of(value).?;
    if (declared.get(.stroke_opacity)) |value| style.stroke_opacity = unit_of(value).?;
    if (declared.get(.fill_rule)) |value| style.fill_rule = rule_of(value).?;
    assert(style.fill_opacity >= 0);
    assert(style.stroke_opacity <= 1);
}

fn lines_of(style: *Style, declared: *const Declared, viewport: Viewport) void {
    const font = style.font_size;
    const diagonal = viewport.diagonal();
    if (declared.get(.stroke_width)) |value| {
        const width = numbers.length_of(value).?;
        style.stroke_width = width.px(font, diagonal) orelse style.stroke_width;
    }
    if (declared.get(.stroke_linecap)) |value| style.cap = cap_of(value).?;
    if (declared.get(.stroke_linejoin)) |value| style.join = join_of(value).?;
    if (declared.get(.stroke_miterlimit)) |value| style.miter_limit = miter_limit_of(value).?;
    if (declared.get(.stroke_dasharray)) |value| dashes_of(style, value, font, diagonal);
    if (declared.get(.stroke_dashoffset)) |value| {
        const offset = numbers.length_of(value).?;
        style.dash_offset = offset.px(font, diagonal) orelse style.dash_offset;
    }
    assert(style.dash_count <= path_mod.dash_max);
    assert(style.miter_limit >= 1);
}

fn fonts_of(style: *Style, parent: *const Style, declared: *const Declared) void {
    if (declared.get(.font_size)) |value| sized: {
        // CSS 2.1, 15.7
        const size = numbers.length_of(value) orelse break :sized;
        const px = size.px(parent.font_size, parent.font_size) orelse break :sized;
        if (px >= 0) style.font_size = px;
    }
    if (declared.get(.font_family)) |value| style.family = family_of(value);
    if (declared.get(.font_weight)) |value| style.bold = bold_of(value);
    if (declared.get(.font_style)) |value| {
        style.italic = std.mem.eql(u8, value, "italic") or std.mem.eql(u8, value, "oblique");
    }
    if (declared.get(.text_anchor)) |value| style.anchor = anchor_of(value).?;
    assert(style.font_size >= 0);
    assert(std.math.isFinite(style.font_size));
}

/// A limit of 1 or more (SVG 1.1, 11.4).
fn miter_limit_of(value: []const u8) ?f32 {
    const limit = numbers.number_of(value) orelse return null;
    return if (limit >= 1) limit else null;
}

/// Whether `value` is `none`, or starts with a length as a dash array does (11.4).
fn is_dash_array(value: []const u8) bool {
    var s: numbers.Scanner = .{ .text = value };
    return is_word(value, &.{"none"}) or s.length() != null;
}

/// A dash array (11.4): lengths, an odd count of them given twice over. Solid for `none`, a
/// negative length, lengths all none, or more than `dash_given_max`.
fn dashes_of(style: *Style, value: []const u8, font: f32, diagonal: f32) void {
    style.dash_count = 0;
    var s: numbers.Scanner = .{ .text = value };
    var given: [dash_given_max]f32 = undefined;
    var count: u32 = 0;
    var sum: f32 = 0;
    for (0..dash_given_max + 1) |_| {
        if (s.done()) break;
        if (count == dash_given_max) return;
        const length = s.length() orelse return;
        const px = length.px(font, diagonal) orelse return;
        if (px < 0) return;
        given[count] = px;
        sum += px;
        count += 1;
        s.skip_separator();
    }
    if (!(sum > 0)) return;
    const repeats: u32 = if (count % 2 == 1) 2 else 1;
    for (0..repeats) |round| {
        @memcpy(style.dashes[round * count ..][0..count], given[0..count]);
    }
    style.dash_count = count * repeats;
    assert(style.dash_count % 2 == 0);
    assert(style.dash_count <= path_mod.dash_max);
}

/// A number from 0 to 1, held there (`opacity` and its kin, 14.5); null for none.
fn unit_of(value: []const u8) ?f32 {
    const number = numbers.number_of(value) orelse return null;
    return std.math.clamp(number, 0, 1);
}

fn rule_of(value: []const u8) ?raster.Rule {
    if (std.mem.eql(u8, value, "nonzero")) return .nonzero;
    if (std.mem.eql(u8, value, "evenodd")) return .even_odd;
    return null;
}

fn cap_of(value: []const u8) ?path_mod.Cap {
    if (std.mem.eql(u8, value, "butt")) return .butt;
    if (std.mem.eql(u8, value, "round")) return .round;
    if (std.mem.eql(u8, value, "square")) return .square;
    return null;
}

fn join_of(value: []const u8) ?path_mod.Join {
    if (std.mem.eql(u8, value, "miter")) return .miter;
    if (std.mem.eql(u8, value, "round")) return .round;
    if (std.mem.eql(u8, value, "bevel")) return .bevel;
    return null;
}

fn anchor_of(value: []const u8) ?Anchor {
    if (std.mem.eql(u8, value, "start")) return .start;
    if (std.mem.eql(u8, value, "middle")) return .middle;
    if (std.mem.eql(u8, value, "end")) return .end;
    return null;
}

/// Bold from `bold`, `bolder` or a weight of 600 and more (CSS 2.1, 15.6).
fn bold_of(value: []const u8) bool {
    if (std.mem.eql(u8, value, "bold") or std.mem.eql(u8, value, "bolder")) return true;
    const weight = numbers.number_of(value) orelse return false;
    const bold_least = 600;
    return weight >= bold_least;
}

/// The family of the first name in a `font-family` list noface knows the kind of: sans for
/// none, as most drawings set their text in it.
fn family_of(value: []const u8) Family {
    const known = [_]struct { []const u8, Family }{
        .{ "serif", .serif },            .{ "sans-serif", .sans }, .{ "monospace", .mono },
        .{ "times", .serif },            .{ "georgia", .serif },   .{ "courier", .mono },
        .{ "helvetica", .sans },         .{ "arial", .sans },      .{ "verdana", .sans },
        .{ "liberation serif", .serif },
    };
    var names = std.mem.splitScalar(u8, value, ',');
    while (names.next()) |written| {
        const name = std.mem.trim(u8, written, css.whitespace ++ "\"'");
        for (known) |entry| {
            if (std.ascii.startsWithIgnoreCase(name, entry[0])) return entry[1];
        }
    }
    return .sans;
}

/// A paint (11.2): `none`, a colour, or `url(#id)` with what follows it as the colour
/// to use when the server isn't found; null for what isn't one.
fn painting_of(value: []const u8, current: Color) ?Painting {
    if (std.mem.eql(u8, value, "none")) return .none;
    if (url_id(value)) |id| {
        const close = std.mem.indexOfScalar(u8, value, ')').?;
        const rest = std.mem.trim(u8, value[close + 1 ..], css.whitespace);
        const fallback = if (std.mem.eql(u8, rest, "none")) null else color_of(rest, current);
        return .{ .server = .{ .id = id, .fallback = fallback } };
    }
    const found = color_of(value, current) orelse return null;
    return .{ .color = found };
}

/// The id a local IRI reference names (`url(#id)`, 5.3.2): null for anything else.
fn url_id(value: []const u8) ?[]const u8 {
    const prefix = "url(";
    if (!std.mem.startsWith(u8, value, prefix)) return null;
    const close = std.mem.indexOfScalar(u8, value, ')') orelse return null;
    var inside = std.mem.trim(u8, value[prefix.len..close], css.whitespace ++ "\"'");
    if (inside.len < 2 or inside[0] != '#') return null;
    inside = inside[1..];
    assert(inside.len > 0);
    return inside;
}

/// A colour as SVG writes one (4.2, 4.4, CSS 2.1 4.3.6), `current` for `currentColor`, with
/// CSS Color 4's `rgba()` and `transparent`: null for anything else.
fn color_of(value: []const u8, current: Color) ?Color {
    if (std.ascii.eqlIgnoreCase(value, "currentColor")) return current;
    if (std.ascii.eqlIgnoreCase(value, "transparent")) return .{ .gray = 0, .alpha = 0 };
    if (value.len > 0 and value[0] == '#') return hex_color(value[1..]);
    if (std.ascii.startsWithIgnoreCase(value, "rgb")) return functional_color(value);
    for (named_colors) |named| {
        if (std.ascii.eqlIgnoreCase(named[0], value)) return rgb_color(named[1], 1);
    }
    return null;
}

/// `rrggbb` or `rgb` (each digit doubled) in hexadecimal.
fn hex_color(digits: []const u8) ?Color {
    if (digits.len != 3 and digits.len != 6) return null;
    const value = std.fmt.parseInt(u24, digits, 16) catch return null;
    if (digits.len == 6) return rgb_color(value, 1);
    const red: u24 = (value >> 8) * 0x11;
    const green: u24 = ((value >> 4) & 0xf) * 0x11;
    const blue: u24 = (value & 0xf) * 0x11;
    return rgb_color(red << 16 | green << 8 | blue, 1);
}

/// `rgb(r, g, b)` or `rgba(r, g, b, a)`: each channel a number to 255 or a percentage.
fn functional_color(value: []const u8) ?Color {
    const open = std.mem.indexOfScalar(u8, value, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, value, ')') orelse return null;
    if (close < open) return null;
    var s: numbers.Scanner = .{ .text = value[open + 1 .. close] };
    var channels: [3]f32 = undefined;
    for (&channels, 0..) |*channel, index| {
        if (index > 0) s.skip_separator();
        const length = s.length() orelse return null;
        const most: f32 = std.math.maxInt(u8);
        channel.* = switch (length.unit) {
            .percent => length.value / 100,
            else => length.value / most,
        };
    }
    var alpha: f32 = 1;
    s.skip_separator();
    if (s.number()) |given| alpha = std.math.clamp(given, 0, 1);
    const gray = color.of_numbers(.rgb, &.{
        std.math.clamp(channels[0], 0, 1),
        std.math.clamp(channels[1], 0, 1),
        std.math.clamp(channels[2], 0, 1),
    });
    return .{ .gray = gray, .alpha = alpha };
}

fn rgb_color(rgb: u24, alpha: f32) Color {
    assert(alpha >= 0);
    assert(alpha <= 1);
    const most: f64 = std.math.maxInt(u8);
    const channels = [3]f64{
        @as(f64, @floatFromInt(rgb >> 16)) / most,
        @as(f64, @floatFromInt((rgb >> 8) & 0xff)) / most,
        @as(f64, @floatFromInt(rgb & 0xff)) / most,
    };
    return .{ .gray = color.of_numbers(.rgb, &channels), .alpha = alpha };
}

/// The colour keywords (SVG 1.1, 4.4), with CSS Color 4's `rebeccapurple`.
const named_colors = [_]struct { []const u8, u24 }{
    .{ "aliceblue", 0xf0f8ff },            .{ "antiquewhite", 0xfaebd7 },
    .{ "aqua", 0x00ffff },                 .{ "aquamarine", 0x7fffd4 },
    .{ "azure", 0xf0ffff },                .{ "beige", 0xf5f5dc },
    .{ "bisque", 0xffe4c4 },               .{ "black", 0x000000 },
    .{ "blanchedalmond", 0xffebcd },       .{ "blue", 0x0000ff },
    .{ "blueviolet", 0x8a2be2 },           .{ "brown", 0xa52a2a },
    .{ "burlywood", 0xdeb887 },            .{ "cadetblue", 0x5f9ea0 },
    .{ "chartreuse", 0x7fff00 },           .{ "chocolate", 0xd2691e },
    .{ "coral", 0xff7f50 },                .{ "cornflowerblue", 0x6495ed },
    .{ "cornsilk", 0xfff8dc },             .{ "crimson", 0xdc143c },
    .{ "cyan", 0x00ffff },                 .{ "darkblue", 0x00008b },
    .{ "darkcyan", 0x008b8b },             .{ "darkgoldenrod", 0xb8860b },
    .{ "darkgray", 0xa9a9a9 },             .{ "darkgreen", 0x006400 },
    .{ "darkgrey", 0xa9a9a9 },             .{ "darkkhaki", 0xbdb76b },
    .{ "darkmagenta", 0x8b008b },          .{ "darkolivegreen", 0x556b2f },
    .{ "darkorange", 0xff8c00 },           .{ "darkorchid", 0x9932cc },
    .{ "darkred", 0x8b0000 },              .{ "darksalmon", 0xe9967a },
    .{ "darkseagreen", 0x8fbc8f },         .{ "darkslateblue", 0x483d8b },
    .{ "darkslategray", 0x2f4f4f },        .{ "darkslategrey", 0x2f4f4f },
    .{ "darkturquoise", 0x00ced1 },        .{ "darkviolet", 0x9400d3 },
    .{ "deeppink", 0xff1493 },             .{ "deepskyblue", 0x00bfff },
    .{ "dimgray", 0x696969 },              .{ "dimgrey", 0x696969 },
    .{ "dodgerblue", 0x1e90ff },           .{ "firebrick", 0xb22222 },
    .{ "floralwhite", 0xfffaf0 },          .{ "forestgreen", 0x228b22 },
    .{ "fuchsia", 0xff00ff },              .{ "gainsboro", 0xdcdcdc },
    .{ "ghostwhite", 0xf8f8ff },           .{ "gold", 0xffd700 },
    .{ "goldenrod", 0xdaa520 },            .{ "gray", 0x808080 },
    .{ "grey", 0x808080 },                 .{ "green", 0x008000 },
    .{ "greenyellow", 0xadff2f },          .{ "honeydew", 0xf0fff0 },
    .{ "hotpink", 0xff69b4 },              .{ "indianred", 0xcd5c5c },
    .{ "indigo", 0x4b0082 },               .{ "ivory", 0xfffff0 },
    .{ "khaki", 0xf0e68c },                .{ "lavender", 0xe6e6fa },
    .{ "lavenderblush", 0xfff0f5 },        .{ "lawngreen", 0x7cfc00 },
    .{ "lemonchiffon", 0xfffacd },         .{ "lightblue", 0xadd8e6 },
    .{ "lightcoral", 0xf08080 },           .{ "lightcyan", 0xe0ffff },
    .{ "lightgoldenrodyellow", 0xfafad2 }, .{ "lightgray", 0xd3d3d3 },
    .{ "lightgreen", 0x90ee90 },           .{ "lightgrey", 0xd3d3d3 },
    .{ "lightpink", 0xffb6c1 },            .{ "lightsalmon", 0xffa07a },
    .{ "lightseagreen", 0x20b2aa },        .{ "lightskyblue", 0x87cefa },
    .{ "lightslategray", 0x778899 },       .{ "lightslategrey", 0x778899 },
    .{ "lightsteelblue", 0xb0c4de },       .{ "lightyellow", 0xffffe0 },
    .{ "lime", 0x00ff00 },                 .{ "limegreen", 0x32cd32 },
    .{ "linen", 0xfaf0e6 },                .{ "magenta", 0xff00ff },
    .{ "maroon", 0x800000 },               .{ "mediumaquamarine", 0x66cdaa },
    .{ "mediumblue", 0x0000cd },           .{ "mediumorchid", 0xba55d3 },
    .{ "mediumpurple", 0x9370db },         .{ "mediumseagreen", 0x3cb371 },
    .{ "mediumslateblue", 0x7b68ee },      .{ "mediumspringgreen", 0x00fa9a },
    .{ "mediumturquoise", 0x48d1cc },      .{ "mediumvioletred", 0xc71585 },
    .{ "midnightblue", 0x191970 },         .{ "mintcream", 0xf5fffa },
    .{ "mistyrose", 0xffe4e1 },            .{ "moccasin", 0xffe4b5 },
    .{ "navajowhite", 0xffdead },          .{ "navy", 0x000080 },
    .{ "oldlace", 0xfdf5e6 },              .{ "olive", 0x808000 },
    .{ "olivedrab", 0x6b8e23 },            .{ "orange", 0xffa500 },
    .{ "orangered", 0xff4500 },            .{ "orchid", 0xda70d6 },
    .{ "palegoldenrod", 0xeee8aa },        .{ "palegreen", 0x98fb98 },
    .{ "paleturquoise", 0xafeeee },        .{ "palevioletred", 0xdb7093 },
    .{ "papayawhip", 0xffefd5 },           .{ "peachpuff", 0xffdab9 },
    .{ "peru", 0xcd853f },                 .{ "pink", 0xffc0cb },
    .{ "plum", 0xdda0dd },                 .{ "powderblue", 0xb0e0e6 },
    .{ "purple", 0x800080 },               .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xff0000 },                  .{ "rosybrown", 0xbc8f8f },
    .{ "royalblue", 0x4169e1 },            .{ "saddlebrown", 0x8b4513 },
    .{ "salmon", 0xfa8072 },               .{ "sandybrown", 0xf4a460 },
    .{ "seagreen", 0x2e8b57 },             .{ "seashell", 0xfff5ee },
    .{ "sienna", 0xa0522d },               .{ "silver", 0xc0c0c0 },
    .{ "skyblue", 0x87ceeb },              .{ "slateblue", 0x6a5acd },
    .{ "slategray", 0x708090 },            .{ "slategrey", 0x708090 },
    .{ "snow", 0xfffafa },                 .{ "springgreen", 0x00ff7f },
    .{ "steelblue", 0x4682b4 },            .{ "tan", 0xd2b48c },
    .{ "teal", 0x008080 },                 .{ "thistle", 0xd8bfd8 },
    .{ "tomato", 0xff6347 },               .{ "turquoise", 0x40e0d0 },
    .{ "violet", 0xee82ee },               .{ "wheat", 0xf5deb3 },
    .{ "white", 0xffffff },                .{ "whitesmoke", 0xf5f5f5 },
    .{ "yellow", 0xffff00 },               .{ "yellowgreen", 0x9acd32 },
};

comptime {
    const svg_keywords = 147;
    const css_keywords_added = 1;
    assert(named_colors.len == svg_keywords + css_keywords_added);
}

test "a property given no value is as one not given: what's inherited stays" {
    const parent: Style = .{
        .fill_opacity = 0.5,
        .stroke_opacity = 0.5,
        .fill_rule = .even_odd,
        .bold = true,
        .italic = true,
        .family = .serif,
        .dash_count = 2,
        .dashes = @splat(3),
    };
    var sheet: Sheet = .{};
    sheet.settle();
    const ways = [_][]const u8{ "{s} ", "{s}='' ", "{s}=' ' ", "style='{s}:' " };
    inline for (ways) |way| {
        for (property_names) |name| {
            var buffer: [64]u8 = undefined;
            const attributes = try std.fmt.bufPrint(&buffer, " " ++ way, .{name});
            var budget: Budget = .{ .left = 1 << 20 };
            const declared: Declared = .of(.of("rect", attributes), &.{}, &sheet, &budget);
            try std.testing.expect(!declared.any());
            const style = computed(&parent, &declared, .{ .width = 10, .height = 10 });
            try std.testing.expect(std.meta.eql(parent, style));
        }
    }
}

test "colours are read in every way SVG writes them, made gray as RGB is" {
    const red = color_of("red", black).?;
    try std.testing.expectEqual(red.gray, color_of("#f00", black).?.gray);
    try std.testing.expectEqual(red.gray, color_of("#FF0000", black).?.gray);
    try std.testing.expectEqual(red.gray, color_of("rgb(255, 0, 0)", black).?.gray);
    try std.testing.expectEqual(red.gray, color_of("rgb(100%,0%,0%)", black).?.gray);
    try std.testing.expectEqual(@as(u8, 255), color_of("White", black).?.gray);
    try std.testing.expectEqual(@as(f32, 0.5), color_of("rgba(0,0,0,0.5)", black).?.alpha);
    try std.testing.expectEqual(@as(f32, 0), color_of("transparent", black).?.alpha);
    const current: Color = .{ .gray = 77 };
    try std.testing.expectEqual(current, color_of("currentColor", current).?);
    try std.testing.expect(color_of("#ff00", black) == null);
    try std.testing.expect(color_of("nocolour", black) == null);
    try std.testing.expect(red.gray > 0);
    try std.testing.expect(red.gray < 255);
}

/// Of elements any rule may be for.
const any_names: Names = .{ .more = true };

test "a style comes from its style attribute, the sheet's rules, its attributes, its parent" {
    var budget: Budget = .unlimited;
    var sheet: Sheet = .{};
    sheet.source_begun();
    sheet.add("/* made */ @media print { .x { fill: blue } } .fil0 {fill:red} " ++
        "path.fil0 { stroke: #00f } #a, g > p { stroke-width: 3 } " ++
        ".text{font-size:1500px}", &any_names, &budget);
    try std.testing.expectEqual(@as(u32, 5), sheet.count);
    const parent: Style = .{ .fill_rule = .even_odd };
    sheet.settle();
    const element: css.Element = .of("path", " id='a' class='fil0 other' fill='green' " ++
        "stroke-width='2' style='stroke-width: 5; opacity: 0.5 !important'");
    const declared = Declared.of(element, &.{}, &sheet, &budget);
    const style = computed(&parent, &declared, .{ .width = 100, .height = 100 });
    const red = color_of("red", black).?;
    try std.testing.expectEqual(red.gray, style.fill.color.gray);
    try std.testing.expectEqual(color_of("blue", black).?.gray, style.stroke.color.gray);
    try std.testing.expectEqual(@as(f32, 5), style.stroke_width);
    try std.testing.expectEqual(@as(f32, 0.5), style.opacity);
    try std.testing.expectEqual(raster.Rule.even_odd, style.fill_rule);
}

test "an important value is over one that isn't, in a rule, a later one or the element's own" {
    var budget: Budget = .unlimited;
    var sheet: Sheet = .{};
    sheet.source_begun();
    sheet.add("path { stroke-width: 3 !important; stroke-width: 2; opacity: 0.5 !important } " ++
        "#a { stroke-width: 4; opacity: 0.2; fill-opacity: 0.3 !important }", &any_names, &budget);
    sheet.settle();
    const element: css.Element = .of("path", " id='a' " ++
        "style='stroke-width: 5; opacity: 0.7 !important; fill-opacity:; fill-opacity: 1; " ++
        "stroke: red !x; stroke: white; stroke: foo !important; stroke-linecap: 3 !important'");
    const declared = Declared.of(element, &.{}, &sheet, &budget);
    try std.testing.expectEqualStrings("3", declared.get(.stroke_width).?);
    try std.testing.expectEqualStrings("0.7", declared.get(.opacity).?);
    try std.testing.expectEqualStrings("0.3", declared.get(.fill_opacity).?);
    try std.testing.expectEqualStrings("white", declared.get(.stroke).?);
    try std.testing.expect(declared.get(.stroke_linecap) == null);
}

test "a child inherits its parent's style, though not how opaque it is" {
    const style: Style = .{ .opacity = 0.5, .stroke_width = 5 };
    const child = computed(&style, &.{}, .{ .width = 100, .height = 100 });
    try std.testing.expectEqual(@as(f32, 1), child.opacity);
    try std.testing.expectEqual(@as(f32, 5), child.stroke_width);
}

test "paints, dashes and fonts are read as SVG gives them" {
    var declared: Declared = .{};
    declared.from_text("fill: url(#grad) #808080; stroke-dasharray: 5, 3, 2; " ++
        "font-family: 'Times New Roman', serif; font-weight: 700; text-anchor: middle");
    const style = computed(&.{}, &declared, .{ .width = 10, .height = 10 });
    try std.testing.expectEqualStrings("grad", style.fill.server.id);
    try std.testing.expect(style.fill.server.fallback != null);
    const odd_count = 3;
    try std.testing.expectEqual(@as(u32, 2 * odd_count), style.dash_count);
    try std.testing.expectEqual(@as(f32, 5), style.dashes[3]);
    try std.testing.expectEqual(Family.serif, style.family);
    try std.testing.expect(style.bold);
    try std.testing.expectEqual(Anchor.middle, style.anchor);
    var negative: Declared = .{};
    negative.from_text("stroke-dasharray: 5 -1; fill: inherit");
    const solid = computed(&style, &negative, .{ .width = 10, .height = 10 });
    try std.testing.expectEqual(@as(u32, 0), solid.dash_count);
    try std.testing.expectEqualStrings("grad", solid.fill.server.id);
}

test "a font's size and a colour are the element's own to its lengths and `currentColor`" {
    var declared: Declared = .{};
    declared.from_text("stroke: currentColor; stroke-width: 2em; font-size: 50%; color: white");
    const parent: Style = .{ .font_size = 40 };
    const style = computed(&parent, &declared, .{ .width = 10, .height = 10 });
    try std.testing.expectEqual(@as(f32, 20), style.font_size);
    try std.testing.expectEqual(@as(f32, 40), style.stroke_width);
    try std.testing.expectEqual(@as(u8, 255), style.stroke.color.gray);
}

test "a value out of its property's range leaves it as the parent's, a dash array solid" {
    const parent: Style = .{ .font_size = 20, .miter_limit = 3, .dash_count = 2 };
    const dashes: [dash_given_max + 1][2]u8 = comptime @splat("1 ".*);
    const long = comptime std.mem.sliceAsBytes(&dashes);
    const texts = [_][]const u8{
        "font-size: -1px; stroke-miterlimit: 0.5; stroke-dasharray: 1e38in",
        "font-size: 1e38in; stroke-miterlimit: -1; stroke-dasharray: " ++ long,
    };
    for (texts) |text| {
        var declared: Declared = .{};
        declared.from_text(text);
        const style = computed(&parent, &declared, .{ .width = 10, .height = 10 });
        try std.testing.expectEqual(parent.font_size, style.font_size);
        try std.testing.expectEqual(parent.miter_limit, style.miter_limit);
        try std.testing.expectEqual(@as(u32, 0), style.dash_count);
    }
}

test "a source's rules past its room are passed over, never the next's, a later one's last" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var text: std.ArrayList(u8) = .empty;
    for (0..rules_max + 10) |_| try text.appendSlice(arena.allocator(), "g{margin:0}p{fill:red}");
    var budget: Budget = .unlimited;
    var sheet: Sheet = .{};
    sheet.source_begun();
    sheet.add(text.items, &any_names, &budget);
    try std.testing.expectEqual(@as(u32, rules_max), sheet.count);
    sheet.source_begun();
    sheet.add("p { fill: white }", &any_names, &budget);
    try std.testing.expectEqual(@as(u32, rules_max + 1), sheet.count);
    sheet.settle();
    const declared: Declared = .of(.of("p", ""), &.{}, &sheet, &budget);
    const style = computed(&.{}, &declared, .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(@as(u8, 255), style.fill.color.gray);
}

test "declarations and sheets are no longer read once the picture's time is spent" {
    var sheet: Sheet = .{};
    sheet.source_begun();
    const rules = "p { fill: white } p { fill: red; stroke: red }";
    const matched = "fill: white ".len * 2;
    var budget: Budget = .{ .left = (rules.len + matched) * declaration_byte_work };
    sheet.add(rules, &any_names, &budget);
    try std.testing.expectEqual(@as(u64, matched * declaration_byte_work), budget.left);
    sheet.settle();
    const declared: Declared = .of(.of("p", ""), &.{}, &sheet, &budget);
    try std.testing.expectEqualStrings("white", declared.get(.fill).?);
    try std.testing.expect(declared.get(.stroke) == null);
    try std.testing.expectEqual(@as(u64, 0), budget.left);
    sheet.source_begun();
    sheet.add(rules, &any_names, &budget);
    try std.testing.expectEqual(@as(u32, 2), sheet.count);
}
