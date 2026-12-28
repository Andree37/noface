//! An SVG element's style (SVG 1.1 Second Edition, 6): the properties noface draws by,
//! each from the element's `style` attribute (6.4), else the style sheet's rule that
//! matches it with the greatest specificity, the later of two alike (6.4, CSS 2.1 6.4.3),
//! else its presentation attribute (6.4), else inherited from its parent where the
//! property is inherited (6.15), else its initial value. A style sheet is a `<style>`
//! element's text (6.4): its rules of simple selectors (a type, `.class`, `#id`, `*`,
//! together, in comma-separated groups) are read; a rule of any other selector, any
//! at-rule, and one declaring nothing noface draws by, is passed over, as a reader that
//! doesn't support it does (CSS 2.1, 4.1.7). An SVG written into a chapter is one
//! document with it, so the chapter's rules come before the SVG's own (`Sheet`).
//! Colours are made gray as a PDF's RGB colours are (color.zig), so a colour and a
//! picture's pixel of it are the one gray. Properties of what noface doesn't draw
//! (filters, masks, markers) aren't read: their elements draw nothing.
const std = @import("std");
const assert = std.debug.assert;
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
/// The most classes a selector names at once, and an element's `class` read for.
const selector_classes_max = 4;
/// The most a dash array holds (path.zig's), its lengths given twice over when it has
/// an odd count (SVG 1.1, 11.4).
const dash_given_max = path_mod.dash_max / 2;
/// The miter limit an element starts with (11.4, `stroke-miterlimit`).
const miter_limit_initial = 4;
/// Specificity (CSS 2.1, 6.4.3) as one number: an id counts past any count of classes
/// a selector here has, a class past any count of types.
const specificity_id = 100;
const specificity_class = 10;
const specificity_type = 1;

comptime {
    assert(selector_classes_max * specificity_class < specificity_id);
    assert(specificity_type < specificity_class);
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

/// The family a `font-family` comes to among the faces noface has (stand_in.zig): the
/// first of its names that's a generic family or names one noface knows the kind of,
/// sans-serif otherwise, as most drawings set their text in it.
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

    /// The style an element whose parent is styled `parent` starts with: what's
    /// inherited (6.15, each property's definition), and the rest initial, but where
    /// `declared` says `inherit` of one that isn't.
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

/// An element as the style sheet's selectors see it.
pub const Element = struct {
    name: []const u8,
    attributes: []const u8,
};

/// A simple selector (CSS 2.1, 5.2): a type or `*`, an id, and classes, each when given.
const Selector = struct {
    name: ?[]const u8 = null,
    id: ?[]const u8 = null,
    classes: [selector_classes_max][]const u8 = undefined,
    class_count: u32 = 0,

    // Assertions: it reads the file's own style, which may hold anything.
    fn matches(selector: *const Selector, element: Element) bool {
        assert(selector.class_count <= selector_classes_max);
        if (selector.name) |name| {
            if (!std.mem.eql(u8, name, element.name)) return false;
        }
        if (selector.id) |id| {
            const own = xml.attribute(element.attributes, "id") orelse return false;
            if (!std.mem.eql(u8, id, own)) return false;
        }
        const classes = xml.attribute(element.attributes, "class") orelse "";
        for (selector.classes[0..selector.class_count]) |class| {
            if (!has_word(classes, class)) return false;
        }
        return true;
    }

    fn specificity(selector: *const Selector) u32 {
        var sum = selector.class_count * specificity_class;
        if (selector.id != null) sum += specificity_id;
        if (selector.name != null) sum += specificity_type;
        assert(sum < 2 * specificity_id);
        return sum;
    }
};

/// A rule of a style sheet: its selector, and its declarations' text.
const Rule = struct {
    selector: Selector,
    declarations: []const u8,
};

/// The rules of a document's style sheets, in the order they're written, source after
/// source: each source has room of its own, so a chapter's many rules never crowd out
/// those of an SVG written into it.
pub const Sheet = struct {
    rules: [rules_max * sources_max]Rule = undefined,
    count: u32 = 0,
    /// The rules held before those past the source being read are passed over.
    count_most: u32 = 0,

    /// The rules added from here on come from the next source.
    pub fn source_begun(sheet: *Sheet) void {
        assert(sheet.count <= sheet.count_most);
        sheet.count_most = sheet.count + rules_max;
        assert(sheet.count_most <= sheet.rules.len);
    }

    /// The rules in a style sheet's `text` added after those before: what isn't a rule
    /// of simple selectors passed over. None once `budget` can't pay for reading it.
    pub fn add(sheet: *Sheet, text: []const u8, budget: *Budget) void {
        assert(sheet.count_most > 0); // A source is begun
        assert(sheet.count <= sheet.count_most);
        if (!budget.spend(@as(u64, text.len) * declaration_byte_work)) return;
        var at: u32 = 0;
        // Bounded: each pass moves past a rule or an at-rule, or ends
        while (at < text.len) {
            const start = at;
            at = skip_space_and_comments(text, at);
            if (at >= text.len) break;
            if (text[at] == '@') {
                at = at_rule_end(text, at);
            } else {
                const brace = std.mem.indexOfScalarPos(u8, text, at, '{') orelse break;
                const open: u32 = @intCast(brace);
                const close = block_end(text, open);
                assert(close > open);
                // Inside its braces, or to the text's end where it never closes
                const closed = text[close - 1] == '}' and close - 1 > open;
                const inside_end = if (closed) close - 1 else close;
                sheet.add_group(text[at..open], text[open + 1 .. inside_end]);
                at = close;
            }
            assert(at > start);
        }
    }

    /// A rule of `selectors`, a comma-separated group, and its `declarations`: one rule
    /// a selector, past the source's `rules_max` none; and none for declarations of
    /// nothing noface draws by, which most of a chapter's rules are, set for its text.
    // Assertions: it reads the file's own style, which may hold anything.
    fn add_group(sheet: *Sheet, selectors: []const u8, declarations: []const u8) void {
        if (sheet.count == sheet.count_most) return;
        var read: Declared = .{};
        read.from_text(declarations);
        for (read.values) |value| {
            if (value != null) break;
        } else return; // Nothing drawn by
        var group = std.mem.splitScalar(u8, selectors, ',');
        while (group.next()) |text| {
            if (sheet.count == sheet.count_most) return;
            const selector = selector_of(std.mem.trim(u8, text, " \t\r\n")) orelse continue;
            sheet.rules[sheet.count] = .{ .selector = selector, .declarations = declarations };
            sheet.count += 1;
        }
        assert(sheet.count <= sheet.count_most);
    }
};

/// The declared value of each property an element sets, by its rules' order: its
/// presentation attributes, the sheet's rules from the least specific, then its
/// `style` attribute, each over the one before.
pub const Declared = struct {
    values: [property_count]?[]const u8 = @splat(null),

    /// `element`'s, the reading of the rules that match it charged to `budget`: once
    /// it's spent, those left aren't read, as nothing more is drawn.
    pub fn of(element: Element, sheet: *const Sheet, budget: *Budget) Declared {
        assert(sheet.count <= sheet.rules.len);
        var declared: Declared = .{};
        for (std.enums.values(Property), &declared.values) |property, *value| {
            value.* = xml.attribute(element.attributes, property_names[@backingInt(property)]);
        }
        declared.from_rules(element, sheet, budget);
        if (xml.attribute(element.attributes, "style")) |style| declared.from_text(style);
        assert(declared.values.len == property_count);
        return declared;
    }

    /// The matching rules' declarations, from the least specific, the later of two alike
    /// after the earlier.
    fn from_rules(
        declared: *Declared,
        element: Element,
        sheet: *const Sheet,
        budget: *Budget,
    ) void {
        assert(sheet.count <= sheet.rules.len);
        var matched: [rules_max * sources_max]u32 = undefined;
        var count: u32 = 0;
        for (sheet.rules[0..sheet.count], 0..) |*rule, index| {
            if (!rule.selector.matches(element)) continue;
            matched[count] = @intCast(index);
            count += 1;
        }
        // In order of specificity, written order kept among equals
        std.sort.insertion(u32, matched[0..count], sheet, less_specific);
        for (matched[0..count]) |index| {
            const text = sheet.rules[index].declarations;
            if (!budget.spend(@as(u64, text.len) * declaration_byte_work)) return;
            declared.from_text(text);
        }
        assert(count <= sheet.count);
    }

    /// `text`'s declarations (`name: value; ...`), each over what was declared before.
    // Assertions: it reads the file's own style, which may hold anything.
    fn from_text(declared: *Declared, text: []const u8) void {
        var it = std.mem.splitScalar(u8, text, ';');
        while (it.next()) |declaration| {
            const colon = std.mem.indexOfScalar(u8, declaration, ':') orelse continue;
            const name = std.mem.trim(u8, declaration[0..colon], " \t\r\n");
            var value = std.mem.trim(u8, declaration[colon + 1 ..], " \t\r\n");
            if (std.mem.indexOf(u8, value, "!important")) |bang| {
                value = std.mem.trim(u8, value[0..bang], " \t\r\n");
            }
            const property = property_named(name) orelse continue;
            declared.values[@backingInt(property)] = value;
        }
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

fn less_specific(sheet: *const Sheet, left: u32, right: u32) bool {
    return sheet.rules[left].selector.specificity() < sheet.rules[right].selector.specificity();
}

fn property_named(name: []const u8) ?Property {
    for (property_names, 0..) |known, index| {
        if (std.ascii.eqlIgnoreCase(known, name)) return @fromBackingInt(@intCast(index));
    }
    return null;
}

/// The style of an element whose parent is styled `parent`, as `declared` says, its
/// lengths' percentages of `viewport`.
pub fn computed(parent: *const Style, declared: *const Declared, viewport: Viewport) Style {
    var style = Style.inherit(parent, declared);
    // `currentColor` is the element's own colour, and an `em` its own font's size: so
    // those come first
    if (declared.get(.color)) |value| {
        style.color = color_of(value, parent.color) orelse style.color;
    }
    fonts_of(&style, parent, declared);
    paints_of(&style, declared);
    lines_of(&style, declared, viewport);
    if (declared.get(.opacity)) |value| style.opacity = unit_of(value) orelse 1;
    if (declared.get(.display)) |value| style.displayed = !std.mem.eql(u8, value, "none");
    if (declared.get(.visibility)) |value| style.visible = std.mem.eql(u8, value, "visible");
    if (declared.get(.clip_path)) |value| style.clip_path = url_id(value);
    if (declared.get(.clip_rule)) |value| style.clip_rule = rule_of(value) orelse style.clip_rule;
    if (declared.get(.stop_color)) |value| {
        style.stop_color = color_of(value, style.color) orelse style.stop_color;
    }
    if (declared.get(.stop_opacity)) |value| style.stop_opacity = unit_of(value) orelse 1;
    assert(style.opacity >= 0);
    assert(style.opacity <= 1);
    return style;
}

fn paints_of(style: *Style, declared: *const Declared) void {
    if (declared.get(.fill)) |value| style.fill = painting_of(value, style.color) orelse style.fill;
    if (declared.get(.stroke)) |value| {
        style.stroke = painting_of(value, style.color) orelse style.stroke;
    }
    if (declared.get(.fill_opacity)) |value| style.fill_opacity = unit_of(value) orelse 1;
    if (declared.get(.stroke_opacity)) |value| style.stroke_opacity = unit_of(value) orelse 1;
    if (declared.get(.fill_rule)) |value| style.fill_rule = rule_of(value) orelse style.fill_rule;
    assert(style.fill_opacity >= 0);
    assert(style.stroke_opacity <= 1);
}

fn lines_of(style: *Style, declared: *const Declared, viewport: Viewport) void {
    const font = style.font_size;
    const diagonal = viewport.diagonal();
    if (declared.get(.stroke_width)) |value| {
        if (numbers.length_of(value)) |width| {
            style.stroke_width = width.px(font, diagonal) orelse style.stroke_width;
        }
    }
    if (declared.get(.stroke_linecap)) |value| style.cap = cap_of(value) orelse style.cap;
    if (declared.get(.stroke_linejoin)) |value| style.join = join_of(value) orelse style.join;
    if (declared.get(.stroke_miterlimit)) |value| {
        // Less than 1 is an error (11.4): the limit's kept as it was
        if (numbers.number_of(value)) |limit| {
            if (limit >= 1) style.miter_limit = limit;
        }
    }
    if (declared.get(.stroke_dasharray)) |value| dashes_of(style, value, font, diagonal);
    if (declared.get(.stroke_dashoffset)) |value| {
        if (numbers.length_of(value)) |offset| {
            style.dash_offset = offset.px(font, diagonal) orelse style.dash_offset;
        }
    }
    assert(style.dash_count <= path_mod.dash_max);
    assert(style.miter_limit >= 1);
}

fn fonts_of(style: *Style, parent: *const Style, declared: *const Declared) void {
    if (declared.get(.font_size)) |value| sized: {
        // A percentage, or an em, of the parent's size (CSS 2.1, 15.7); past a float,
        // no size at all
        const size = numbers.length_of(value) orelse break :sized;
        const px = size.px(parent.font_size, parent.font_size) orelse break :sized;
        // Less than none is an error (CSS 2.1, 15.7)
        if (px >= 0) style.font_size = px;
    }
    if (declared.get(.font_family)) |value| style.family = family_of(value);
    if (declared.get(.font_weight)) |value| style.bold = bold_of(value);
    if (declared.get(.font_style)) |value| {
        style.italic = std.mem.eql(u8, value, "italic") or std.mem.eql(u8, value, "oblique");
    }
    if (declared.get(.text_anchor)) |value| style.anchor = anchor_of(value) orelse style.anchor;
    assert(style.font_size >= 0);
    assert(std.math.isFinite(style.font_size));
}

/// A dash array (11.4): lengths, an odd count of them given twice over; `none`, a
/// negative length or lengths all none leaves the line solid.
fn dashes_of(style: *Style, value: []const u8, font: f32, diagonal: f32) void {
    style.dash_count = 0;
    var s: numbers.Scanner = .{ .text = value };
    var given: [dash_given_max]f32 = undefined;
    var count: u32 = 0;
    var sum: f32 = 0;
    for (0..dash_given_max + 1) |_| {
        if (s.done()) break;
        if (count == dash_given_max) return; // More than a pattern holds: drawn solid
        const length = s.length() orelse return;
        // A length past a float is as much an error as one less than none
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

/// The family of the first name in a `font-family` list noface knows the kind of.
// Assertions: it reads the file's own style, which may hold anything.
fn family_of(value: []const u8) Family {
    const known = [_]struct { []const u8, Family }{
        .{ "serif", .serif },            .{ "sans-serif", .sans }, .{ "monospace", .mono },
        .{ "times", .serif },            .{ "georgia", .serif },   .{ "courier", .mono },
        .{ "helvetica", .sans },         .{ "arial", .sans },      .{ "verdana", .sans },
        .{ "liberation serif", .serif },
    };
    var names = std.mem.splitScalar(u8, value, ',');
    while (names.next()) |written| {
        const name = std.mem.trim(u8, written, " \t\r\n\"'");
        for (known) |entry| {
            if (std.ascii.startsWithIgnoreCase(name, entry[0])) return entry[1];
        }
    }
    return .sans;
}

/// A paint (11.2): `none`, a colour, or `url(#id)` with what follows it as the colour
/// to use when the server isn't found; null for what isn't one.
// Assertions: it reads the file's own style, which may hold anything.
fn painting_of(value: []const u8, current: Color) ?Painting {
    if (std.mem.eql(u8, value, "none")) return .none;
    if (url_id(value)) |id| {
        const close = std.mem.indexOfScalar(u8, value, ')').?; // As `url_id` found it
        const rest = std.mem.trim(u8, value[close + 1 ..], " \t\r\n");
        const fallback = if (std.mem.eql(u8, rest, "none")) null else color_of(rest, current);
        return .{ .server = .{ .id = id, .fallback = fallback } };
    }
    const found = color_of(value, current) orelse return null;
    return .{ .color = found };
}

/// The id a local IRI reference names (`url(#id)`, 5.3.2): null for anything else.
// Assertions: it reads the file's own style, which may hold anything.
fn url_id(value: []const u8) ?[]const u8 {
    const prefix = "url(";
    if (!std.mem.startsWith(u8, value, prefix)) return null;
    const close = std.mem.indexOfScalar(u8, value, ')') orelse return null;
    var inside = std.mem.trim(u8, value[prefix.len..close], " \t\r\n\"'");
    if (inside.len < 2 or inside[0] != '#') return null;
    inside = inside[1..];
    assert(inside.len > 0);
    return inside;
}

/// A colour as SVG writes one (4.2, CSS 2.1 4.3.6): a keyword (SVG 1.1's colour
/// keywords, 4.4), `#rgb`, `#rrggbb`, `rgb()` or `rgba()` of numbers or percentages,
/// `transparent`, or `currentColor`, `current`; null for anything else.
// Assertions: it reads the file's own style, which may hold anything.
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
// Assertions: it reads the file's own style, which may hold anything.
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
// Assertions: it reads the file's own style, which may hold anything.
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

/// Whether `word` is one of the white-space-separated words of `words`.
fn has_word(words: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, words, " \t\r\n");
    while (it.next()) |own| {
        if (std.mem.eql(u8, own, word)) return true;
    }
    return false;
}

/// A simple selector as written: `*`, a type, `#id`, `.class`, run together; null for
/// any other selector (a combinator, a pseudo-class, an attribute's).
// Assertions: it reads the file's own style, which may hold anything.
fn selector_of(text: []const u8) ?Selector {
    if (text.len == 0) return null;
    var selector: Selector = .{};
    var at: u32 = 0;
    // Bounded: each pass takes a part of the selector
    while (at < text.len) {
        const lead = text[at];
        const start: u32 = if (lead == '.' or lead == '#') at + 1 else at;
        var end = start;
        while (end < text.len and name_byte(text[end])) end += 1;
        const part = text[start..end];
        if (lead == '*' and at == 0) {
            end = at + 1;
        } else if (part.len == 0) {
            return null; // A combinator, a pseudo-class, an attribute selector
        } else if (lead == '.') {
            if (selector.class_count == selector_classes_max) return null;
            selector.classes[selector.class_count] = part;
            selector.class_count += 1;
        } else if (lead == '#') {
            selector.id = part;
        } else if (at == 0) {
            selector.name = part;
        } else return null;
        assert(end > at);
        at = end;
    }
    return selector;
}

fn name_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte >= 0x80;
}

/// Past white space and CSS comments (`/* */`).
fn skip_space_and_comments(text: []const u8, from: u32) u32 {
    var at = from;
    // Bounded: each pass moves past a comment, or ends
    while (at < text.len) {
        while (at < text.len and xml.is_space(text[at])) at += 1;
        if (!std.mem.startsWith(u8, text[at..], "/*")) break;
        const end = std.mem.indexOfPos(u8, text, at + 2, "*/") orelse return @intCast(text.len);
        at = @intCast(end + 2);
    }
    assert(at >= from);
    assert(at <= text.len);
    return at;
}

/// Past an at-rule (CSS 2.1, 4.1.5): to its `;`, or past its block.
fn at_rule_end(text: []const u8, at: u32) u32 {
    assert(at < text.len);
    assert(text[at] == '@');
    for (text[at..], at..) |byte, index| {
        if (byte == ';') return @intCast(index + 1);
        if (byte == '{') return block_end(text, @intCast(index));
    }
    return @intCast(text.len);
}

/// Past the block that opens at `open`, its nested blocks within it.
fn block_end(text: []const u8, open: u32) u32 {
    assert(open < text.len);
    assert(text[open] == '{');
    var depth: u32 = 0;
    for (text[open..], open..) |byte, index| {
        if (byte == '{') depth += 1;
        if (byte == '}') {
            depth -= 1;
            if (depth == 0) return @intCast(index + 1);
        }
    }
    return @intCast(text.len);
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
    assert(named_colors.len == 148); // SVG 1.1's 147, and rebeccapurple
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

test "a style comes from its style attribute, the sheet's rules, its attributes, its parent" {
    var budget: Budget = .unlimited;
    var sheet: Sheet = .{};
    sheet.source_begun();
    sheet.add("/* made */ @media print { .x { fill: blue } } .fil0 {fill:red} " ++
        "path.fil0 { stroke: #00f } #a, g > p { stroke-width: 3 } " ++
        ".text{font-size:1500px}", &budget);
    try std.testing.expectEqual(@as(u32, 4), sheet.count); // The combinator's passed over
    const parent: Style = .{ .fill_rule = .even_odd };
    const element: Element = .{
        .name = "path",
        .attributes = " id='a' class='fil0 other' fill='green' stroke-width='2' " ++
            "style='stroke-width: 5; opacity: 0.5 !important'",
    };
    const declared = Declared.of(element, &sheet, &budget);
    const style = computed(&parent, &declared, .{ .width = 100, .height = 100 });
    const red = color_of("red", black).?;
    try std.testing.expectEqual(red.gray, style.fill.color.gray); // The rule over the attribute
    try std.testing.expectEqual(color_of("blue", black).?.gray, style.stroke.color.gray);
    try std.testing.expectEqual(@as(f32, 5), style.stroke_width); // The style attribute last
    try std.testing.expectEqual(@as(f32, 0.5), style.opacity);
    try std.testing.expectEqual(raster.Rule.even_odd, style.fill_rule); // Inherited
    // Not inherited: a child's opacity starts whole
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
    try std.testing.expectEqual(@as(u32, 6), style.dash_count); // An odd count given twice
    try std.testing.expectEqual(@as(f32, 5), style.dashes[3]);
    try std.testing.expectEqual(Family.serif, style.family);
    try std.testing.expect(style.bold);
    try std.testing.expectEqual(Anchor.middle, style.anchor);
    var negative: Declared = .{};
    negative.from_text("stroke-dasharray: 5 -1; fill: inherit");
    const solid = computed(&style, &negative, .{ .width = 10, .height = 10 });
    try std.testing.expectEqual(@as(u32, 0), solid.dash_count);
    try std.testing.expectEqualStrings("grad", solid.fill.server.id); // Inherited
}

test "a source's rules past its room are passed over, never the next source's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var text: std.ArrayList(u8) = .empty;
    for (0..rules_max + 10) |_| try text.appendSlice(arena.allocator(), "g{margin:0}p{fill:red}");
    var budget: Budget = .unlimited;
    var sheet: Sheet = .{};
    sheet.source_begun();
    sheet.add(text.items, &budget);
    try std.testing.expectEqual(@as(u32, rules_max), sheet.count); // No margin's among them
    sheet.source_begun();
    sheet.add("p { fill: white }", &budget);
    try std.testing.expectEqual(@as(u32, rules_max + 1), sheet.count);
    const declared: Declared = .of(.{ .name = "p", .attributes = "" }, &sheet, &budget);
    const style = computed(&.{}, &declared, .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(@as(u8, 255), style.fill.color.gray); // Of two alike, the later
}

test "reading a rule's declarations stops once the picture's time is spent" {
    var sheet: Sheet = .{};
    sheet.source_begun();
    const rules = "p { fill: white } p { fill: red; stroke: red }";
    const matched = "fill: white ".len * 2;
    var budget: Budget = .{ .left = (rules.len + matched) * declaration_byte_work };
    sheet.add(rules, &budget);
    try std.testing.expectEqual(@as(u64, matched * declaration_byte_work), budget.left);
    const declared: Declared = .of(.{ .name = "p", .attributes = "" }, &sheet, &budget);
    try std.testing.expectEqualStrings("white", declared.get(.fill).?);
    try std.testing.expect(declared.get(.stroke) == null);
    try std.testing.expectEqual(@as(u64, 0), budget.left);
    sheet.source_begun();
    sheet.add(rules, &budget); // Nothing left to read another sheet with
    try std.testing.expectEqual(@as(u32, 2), sheet.count);
}
