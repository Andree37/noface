//! How a chapter's elements are styled (CSS 2.1): by the sheets its head links and
//! holds, read by text/css.zig, and the element's own `style`, over what HTML gives its
//! tag; then inherited down the markup (6.2). Only what a reader leaves to the book is
//! read: slant, weight, small capitals, size against the text round it, alignment, how
//! far in a block is set, what's hidden, and a list's and a quotation's marks. The
//! reader's own settings decide the rest, justified text too, and the size and margins
//! most of the book is set at are the reader's (`Usual`).
//!
//! Untrusted, it's bounded: a chapter's sheets by `text_bytes_max` and `rules_max`, a
//! book's by `book_bytes_max` read and `book_tests_max` rules tried on its elements,
//! past which the tags alone style it.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const css = @import("../text/css.zig");
const list_marker = @import("../text/list_marker.zig");
const xml = @import("../base/xml.zig");

/// The most a chapter's sheets hold together: InDesign's and calibre's take some tens
/// of kilobytes.
const text_bytes_max = 1 << 20;
/// The most of their rules kept, each selector of a group one.
const rules_max = 4096;
/// The most kinds of element (tag, classes, id) a chapter's styles are kept for.
const known_max = 4096;
/// The most sheet text read over a book, its chapters linking different ones.
const book_bytes_max = 16 << 20;
/// The most rules tried on elements over a book: each kind of element tries them once.
const book_tests_max = 10_000_000;

/// The ems in a line of a printed book, about: what a margin in per cent is a share of.
const line_ems = 30;
/// CSS's pixels and points in an em of a browser's usual text (CSS 2.1, 4.3.2).
const em_px = 16;
const em_pt = 12;
/// The least and most an element's text is against the book's, however they nest.
const rem_min = 0.1;
const rem_max = 10;

/// A length: in ems of the element's own text, or of the book's.
const Length = union(enum) { own: f32, root: f32 };

/// A list's marks (`list-style-type`): as its tag says, none, or a style named.
pub const Marks = union(enum) { tagged, none, style: list_marker.Style };

/// What's said of an element, by its tag, the sheets or its `style`: null for nothing.
pub const Said = struct {
    italic: ?bool = null,
    bold: ?bool = null,
    small_caps: ?bool = null,
    size: ?Length = null,
    alignment: ?book.Look.Alignment = null,
    margin_left: ?Length = null,
    margin_right: ?Length = null,
    padding_left: ?Length = null,
    padding_right: ?Length = null,
    space_before: ?u8 = null, // By its tag alone, in tenths of a line
    space_after: ?u8 = null,
    hidden: ?bool = null,
    marks: ?Marks = null,
    quoted: ?bool = null, // Whether `<q>` shows its marks

    /// `text`'s declarations, each over what was said before.
    fn declare(said: *Said, text: []const u8) void {
        var declarations: css.Declarations = .{ .text = text };
        while (declarations.next()) |declaration| {
            const property = property_named(declaration.name) orelse continue;
            said.set(property, declaration.value);
        }
    }

    /// `property` said to be `value`; one that isn't a value of it says nothing (4.2).
    // Assertions: it reads the book's own style, which may hold anything.
    fn set(said: *Said, property: Property, value: []const u8) void {
        switch (property) {
            .font => said.set_font(value),
            .font_style => said.italic = is_italic(value) orelse said.italic,
            .font_weight => said.bold = is_bold(value) orelse said.bold,
            .font_variant => said.small_caps = is_small_caps(value) orelse said.small_caps,
            .font_size => said.size = size_of(value) orelse said.size,
            .text_align => said.alignment = alignment_of(value) orelse said.alignment,
            .margin => said.set_sides(value, &said.margin_left, &said.margin_right),
            .padding => said.set_sides(value, &said.padding_left, &said.padding_right),
            .margin_left => said.margin_left = length_of(value) orelse said.margin_left,
            .margin_right => said.margin_right = length_of(value) orelse said.margin_right,
            .padding_left => said.padding_left = length_of(value) orelse said.padding_left,
            .padding_right => said.padding_right = length_of(value) orelse said.padding_right,
            .display => said.hidden = is(value, "none"),
            .list_style => said.marks = marks_of(value) orelse said.marks,
            .quotes => said.quoted = !is(value, "none"),
        }
    }

    /// `font` (15.8): its words before the size, the size, then a family, not read.
    // Assertions: it reads the book's own style, which may hold anything.
    fn set_font(said: *Said, value: []const u8) void {
        said.italic = false; // What it leaves out starts over
        said.bold = false;
        said.small_caps = false;
        var words = std.mem.tokenizeAny(u8, value, xml.whitespace);
        while (words.next()) |word| {
            const slash = std.mem.indexOfScalar(u8, word, '/') orelse word.len;
            if (size_of(word[0..slash])) |size| {
                said.size = size;
                return;
            }
            if (is(word, "normal")) continue;
            if (is_italic(word)) |italic| said.italic = italic;
            if (is_bold(word)) |bold| said.bold = bold;
            if (is_small_caps(word)) |caps| said.small_caps = caps;
        }
    }

    /// The left and right of a shorthand's one to four sides (8.3).
    // Assertions: it reads the book's own style, which may hold anything.
    fn set_sides(_: *const Said, value: []const u8, left: *?Length, right: *?Length) void {
        var words = std.mem.tokenizeAny(u8, value, xml.whitespace);
        const top = words.next() orelse return;
        const second = words.next() orelse top;
        _ = words.next(); // The bottom's
        const fourth = words.next() orelse second;
        right.* = length_of(second) orelse right.*;
        left.* = length_of(fourth) orelse left.*;
    }

    /// What `over` says, over this.
    fn with(said: *const Said, over: *const Said) Said {
        var all = said.*;
        inline for (@typeInfo(Said).@"struct".field_names) |name| {
            if (@field(over, name)) |value| @field(all, name) = value;
        }
        return all;
    }
};

/// The properties read, by their CSS names.
const Property = enum {
    font,
    font_style,
    font_weight,
    font_variant,
    font_size,
    text_align,
    margin,
    padding,
    margin_left,
    margin_right,
    padding_left,
    padding_right,
    display,
    list_style,
    quotes,
};

const property_names = std.StaticStringMap(Property).initComptime(.{
    .{ "font", .font },                      .{ "font-style", .font_style },
    .{ "font-weight", .font_weight },        .{ "font-variant", .font_variant },
    .{ "font-variant-caps", .font_variant }, .{ "font-size", .font_size },
    .{ "text-align", .text_align },          .{ "margin", .margin },
    .{ "padding", .padding },                .{ "margin-left", .margin_left },
    .{ "margin-right", .margin_right },      .{ "padding-left", .padding_left },
    .{ "padding-right", .padding_right },    .{ "display", .display },
    .{ "list-style", .list_style },          .{ "list-style-type", .list_style },
    .{ "quotes", .quotes },
});
/// The longest of their names.
const property_bytes_max = "font-variant-caps".len;

fn property_named(name: []const u8) ?Property {
    if (name.len > property_bytes_max) return null;
    var buffer: [property_bytes_max]u8 = undefined;
    const lower = std.ascii.lowerString(&buffer, name);
    assert(lower.len == name.len);
    return property_names.get(lower);
}

fn is(value: []const u8, word: []const u8) bool {
    assert(word.len > 0);
    return std.ascii.eqlIgnoreCase(value, word);
}

fn is_italic(value: []const u8) ?bool {
    if (is(value, "normal")) return false;
    return if (is(value, "italic") or is(value, "oblique")) true else null;
}

/// `font-weight` (15.6): bold from 600 on, as a face with two weights shows it.
fn is_bold(value: []const u8) ?bool {
    if (is(value, "normal") or is(value, "lighter")) return false;
    if (is(value, "bold") or is(value, "bolder")) return true;
    if (value.len != 3) return null; // 100 to 900
    const weight = std.fmt.parseInt(u32, value, 10) catch return null;
    assert(weight < 1000);
    return weight >= 600;
}

fn is_small_caps(value: []const u8) ?bool {
    if (is(value, "normal")) return false;
    return if (is(value, "small-caps") or is(value, "all-small-caps")) true else null;
}

/// `text-align`: lines set to both margins or to the left are as the reader's own
/// setting has the book's text.
fn alignment_of(value: []const u8) ?book.Look.Alignment {
    if (is(value, "center")) return .center;
    if (is(value, "right") or is(value, "end")) return .right;
    const words = [_][]const u8{ "justify", "left", "start" };
    for (words) |word| if (is(value, word)) return .auto;
    return null;
}

/// The marks a list's items have: the shorthand's other words are a place and a picture.
// Assertions: it reads the book's own style, which may hold anything.
fn marks_of(value: []const u8) ?Marks {
    var words = std.mem.tokenizeAny(u8, value, xml.whitespace);
    while (words.next()) |word| {
        assert(word.len > 0);
        if (is(word, "none")) return .none;
        for (marker_words) |known| {
            if (is(word, known[0])) return .{ .style = known[1] };
        }
    }
    return null;
}

/// `list-style-type`'s keywords (CSS Counter Styles 3, 6) for the styles noface writes.
const marker_words = [_]struct { []const u8, list_marker.Style }{
    .{ "disc", .bullet },             .{ "circle", .bullet },
    .{ "square", .bullet },           .{ "decimal", .decimal },
    .{ "lower-alpha", .lower_alpha }, .{ "lower-latin", .lower_alpha },
    .{ "upper-alpha", .upper_alpha }, .{ "upper-latin", .upper_alpha },
    .{ "lower-roman", .lower_roman }, .{ "upper-roman", .upper_roman },
    .{ "lower-greek", .lower_greek },
};

/// `font-size` (15.7): a length, a share of the text round it, or a keyword, against a
/// browser's usual text (HTML, 15.3.4).
// Assertions: it reads the book's own style, which may hold anything.
fn size_of(value: []const u8) ?Length {
    const keywords = [_]struct { []const u8, Length }{
        .{ "xx-small", .{ .root = 0.56 } }, .{ "x-small", .{ .root = 0.63 } },
        .{ "small", .{ .root = 0.81 } },    .{ "medium", .{ .root = 1 } },
        .{ "large", .{ .root = 1.13 } },    .{ "x-large", .{ .root = 1.5 } },
        .{ "xx-large", .{ .root = 2 } },    .{ "smaller", .{ .own = 0.83 } },
        .{ "larger", .{ .own = 1.2 } },
    };
    for (keywords) |keyword| if (is(value, keyword[0])) return keyword[1];
    if (std.mem.endsWith(u8, value, "%")) {
        return .{ .own = (number_of(value[0 .. value.len - 1]) orelse return null) / 100 };
    }
    const length = length_of(value) orelse return null;
    const zero = switch (length) {
        .own, .root => |ems| !(ems > 0),
    };
    return if (zero) null else length; // A number alone is no size
}

/// A length of text (4.3.2), a share of the line (`line_ems`), or 0: null for none,
/// `auto` among them.
fn length_of(value: []const u8) ?Length {
    const px = 1.0 / @as(f32, em_px);
    const units = [_]struct { []const u8, f32, bool }{
        .{ "rem", 1, false },                      .{ "em", 1, true },
        .{ "ex", 0.5, true },                      .{ "px", px, false },
        .{ "pt", 1.0 / @as(f32, em_pt), false },   .{ "in", 96 * px, false },
        .{ "cm", 96.0 / 2.54 * px, false },        .{ "mm", 96.0 / 25.4 * px, false },
        .{ "%", @as(f32, line_ems) / 100, false },
    };
    for (units) |unit| {
        if (!std.ascii.endsWithIgnoreCase(value, unit[0])) continue;
        const ems = (number_of(value[0 .. value.len - unit[0].len]) orelse return null) * unit[1];
        return if (unit[2]) .{ .own = ems } else .{ .root = ems };
    }
    const bare = number_of(value) orelse return null;
    return if (bare == 0) .{ .root = 0 } else null;
}

/// The most bytes a number is written in.
const number_bytes_max = 16;

fn number_of(text: []const u8) ?f32 {
    if (text.len == 0 or text.len > number_bytes_max) return null;
    if (std.mem.indexOfNone(u8, text, "+-.0123456789") != null) return null;
    const number = std.fmt.parseFloat(f32, text) catch return null;
    assert(!std.math.isNan(number));
    assert(std.math.isFinite(number)); // Of so few digits, no exponent
    return number;
}

/// An element's style, all it inherits with it.
pub const Style = struct {
    italic: bool = false,
    bold: bool = false,
    small_caps: bool = false,
    rem: f32 = 1, // Its text's size against the book's
    alignment: book.Look.Alignment = .auto,
    left: f32 = 0, // How far in it's set, its elements' margins together, in ems
    right: f32 = 0,
    space_before: u8 = 0,
    space_after: u8 = 0,
    marks: Marks = .tagged,
    quoted: bool = true,

    /// An element's, as `said`, in one styled `parent`.
    pub fn of(parent: *const Style, said: *const Said) Style {
        var style = parent.*;
        style.italic = said.italic orelse parent.italic;
        style.bold = said.bold orelse parent.bold;
        style.small_caps = said.small_caps orelse parent.small_caps;
        style.alignment = said.alignment orelse parent.alignment;
        style.space_before = said.space_before orelse parent.space_before;
        style.space_after = said.space_after orelse parent.space_after;
        style.marks = said.marks orelse parent.marks;
        style.quoted = said.quoted orelse parent.quoted;
        if (said.size) |size| style.rem = std.math.clamp(switch (size) {
            .own => |share| parent.rem * share,
            .root => |rem| rem,
        }, rem_min, rem_max);
        const left = style.ems(said.margin_left) + style.ems(said.padding_left);
        const right = style.ems(said.margin_right) + style.ems(said.padding_right);
        style.left = std.math.clamp(parent.left + left, 0, line_ems);
        style.right = std.math.clamp(parent.right + right, 0, line_ems);
        assert(style.rem >= rem_min);
        assert(style.rem <= rem_max);
        assert(style.left <= line_ems);
        assert(style.right <= line_ems);
        return style;
    }

    /// The body's, as `said`: its size and margins are the page's, which are the
    /// reader's.
    pub fn of_body(said: *const Said) Style {
        var style: Style = .of(&.{}, said);
        style.rem = 1;
        style.left = 0;
        style.right = 0;
        assert(style.space_before == 0);
        return style;
    }

    fn ems(style: *const Style, length: ?Length) f32 {
        assert(style.rem > 0);
        return switch (length orelse return 0) {
            .own => |own| own * style.rem,
            .root => |root| root,
        };
    }

    /// A paragraph's look in it, its text `rem` big.
    pub fn look(style: *const Style, rem: f32) book.Look {
        assert(rem >= rem_min);
        assert(rem <= rem_max);
        return .{
            .bold = style.bold,
            .italic = style.italic,
            .small_caps = style.small_caps,
            .size = book.size_class(rem),
            .alignment = style.alignment,
            .left = tenths(style.left),
            .right = tenths(style.right),
            .space_before = style.space_before,
            .space_after = style.space_after,
        };
    }
};

fn tenths(ems: f32) u16 {
    assert(ems >= 0);
    assert(ems <= line_ems);
    return @intFromFloat(@round(ems * 10));
}

/// The rules of the chapter being read, and what they say of each kind of element.
pub const Styles = struct {
    /// What the sheets' text is read into, let go of when a chapter's sheets change.
    memory: std.heap.FixedBufferAllocator,
    rules: []css.Rule,
    said: []Said, // What each rule says
    matched: []u32,
    count: u32 = 0,
    /// A rule names an id, so elements of a kind may differ by theirs.
    by_id: bool = false,
    known: std.AutoHashMapUnmanaged(u64, Said) = .empty,
    /// Which sheets the rules are of: a chapter with the same ones keeps them.
    key: u64 = 0,
    bytes_left: u32 = book_bytes_max,
    tests_left: u32 = book_tests_max,

    /// None yet, in `alloc`, which outlives the book's reading.
    pub fn init(alloc: std.mem.Allocator) error{OutOfMemory}!Styles {
        var styles: Styles = .{
            .memory = .init(try alloc.alloc(u8, text_bytes_max)),
            .rules = try alloc.alloc(css.Rule, rules_max),
            .said = try alloc.alloc(Said, rules_max),
            .matched = try alloc.alloc(u32, rules_max),
        };
        try styles.known.ensureTotalCapacity(alloc, known_max);
        assert(styles.count == 0);
        assert(styles.matched.len == styles.rules.len); // Every rule may match
        return styles;
    }

    /// Whether the rules are those of the sheets `key` stands for: when not, there are
    /// none now, theirs to be added.
    pub fn is_of(styles: *Styles, key: u64) bool {
        assert(styles.count <= rules_max);
        if (styles.key == key) return true;
        styles.memory.reset();
        styles.count = 0;
        styles.by_id = false;
        styles.known.clearRetainingCapacity();
        styles.key = key;
        assert(styles.known.count() == 0);
        return false;
    }

    /// Room for a sheet of `size` bytes, while the chapter's and the book's lasts.
    pub fn room(styles: *Styles, size: u32) ?std.mem.Allocator {
        if (size > styles.bytes_left) return null;
        if (size > styles.memory.buffer.len - styles.memory.end_index) return null;
        styles.bytes_left -= size;
        assert(styles.bytes_left <= book_bytes_max);
        return styles.memory.allocator();
    }

    /// The rules of a sheet's `text`, which stays in `room`, after those before; those
    /// that say nothing read here are left out, as most do.
    pub fn add(styles: *Styles, text: []const u8) void {
        assert(styles.known.count() == 0); // Before any element
        var groups: css.Groups = .{ .text = text };
        while (groups.next()) |group| {
            var said: Said = .{};
            said.declare(group.declarations);
            if (std.meta.eql(said, Said{})) continue;
            var selectors = group.each();
            while (selectors.next()) |selector| {
                if (styles.count == rules_max) return;
                styles.rules[styles.count] = .{
                    .selector = selector,
                    .declarations = group.declarations,
                };
                styles.said[styles.count] = said;
                styles.count += 1;
                if (selector.id != null) styles.by_id = true;
            }
        }
        assert(styles.count <= rules_max);
    }

    /// What's said of the element `tag` opens: by HTML of its tag, `usual`, then the
    /// sheets, then its own `style` (6.4.1).
    pub fn of(styles: *Styles, tag: *const xml.Tag, usual: *const Said) Said {
        const by_rules = styles.by_rules_of(tag);
        var said = usual.with(&by_rules);
        if (xml.attribute(tag.attributes, "style")) |own| said.declare(own);
        assert(styles.count <= rules_max);
        return said;
    }

    /// What the sheets say of it: kept, as a book's elements are of a few kinds.
    fn by_rules_of(styles: *Styles, tag: *const xml.Tag) Said {
        if (styles.count == 0) return .{};
        var hasher = std.hash.Wyhash.init(@intFromBool(styles.by_id));
        hasher.update(tag.name);
        hasher.update(" "); // In no name
        hasher.update(xml.attribute(tag.attributes, "class") orelse "");
        if (styles.by_id) {
            hasher.update("#");
            hasher.update(xml.attribute(tag.attributes, "id") orelse "");
        }
        const kind = hasher.final();
        if (styles.known.get(kind)) |said| return said;
        assert(styles.count <= rules_max);
        if (styles.count > styles.tests_left) return .{};
        styles.tests_left -= styles.count;
        var said: Said = .{};
        const element: css.Element = .{ .name = tag.name, .attributes = tag.attributes };
        const rules = styles.rules[0..styles.count];
        for (css.matching(rules, element, styles.matched)) |index| {
            assert(index < styles.count);
            said = said.with(&styles.said[index]);
        }
        if (styles.known.count() < known_max) styles.known.putAssumeCapacity(kind, said);
        assert(styles.known.count() <= known_max);
        return said;
    }
};

/// A chapter's sheets, in the order its head gives them (HTML, 4.2.4 and 4.2.6): a file
/// linked, or a `<style>`'s text.
pub const Head = struct {
    t: xml.Tokenizer,
    in_style: bool = false,

    pub const Sheet = union(enum) { file: []const u8, text: []const u8 };

    // Assertions: it reads the book's own markup, which may hold anything.
    pub fn next(head: *Head) ?Sheet {
        // Bounded: each token moves on through the markup
        while (head.t.next()) |token| switch (token) {
            .open => |tag| {
                if (std.mem.eql(u8, tag.name, "body")) return null;
                if (!for_screens(tag.attributes)) continue;
                if (std.mem.eql(u8, tag.name, "style")) head.in_style = !tag.self_closing;
                if (!std.mem.eql(u8, tag.name, "link")) continue;
                const relation = xml.attribute(tag.attributes, "rel") orelse continue;
                if (!is(std.mem.trim(u8, relation, xml.whitespace), "stylesheet")) continue;
                return .{ .file = xml.attribute(tag.attributes, "href") orelse continue };
            },
            .close => |name| if (std.mem.eql(u8, name, "style")) {
                head.in_style = false;
            },
            .text => |text| if (head.in_style and text.len > 0) return .{ .text = text },
        };
        return null;
    }

    /// Whether a sheet is for a screen, by its `media`: another's (print's) isn't read.
    fn for_screens(attributes: []const u8) bool {
        const media = xml.attribute(attributes, "media") orelse return true;
        const trimmed = std.mem.trim(u8, media, xml.whitespace);
        return trimmed.len == 0 or is(trimmed, "all") or is(trimmed, "screen");
    }
};

/// How most of a book's text is set, by its characters: that size and those margins are
/// the reader's own, and the rest is set against them. So a book whose every paragraph
/// is small, or in a wide margin, reads at the size and in the margins the reader chose.
pub const Usual = struct {
    sizes: [book.size_scales.len]u64 = @splat(0),
    lefts: [insets]u64 = @splat(0),
    rights: [insets]u64 = @splat(0),

    const insets = line_ems * 10 + 1; // Tenths of an em, none among them

    /// `characters` more of the book's text, not a heading's, set in `look`.
    pub fn count(usual: *Usual, look: *const book.Look, characters: u32) void {
        assert(look.left < insets);
        assert(look.right < insets);
        usual.sizes[look.size] += characters;
        usual.lefts[look.left] += characters;
        usual.rights[look.right] += characters;
    }

    /// `paragraphs`, the book's, set against the usual.
    pub fn settle(usual: *const Usual, paragraphs: []book.Paragraph) void {
        assert(paragraphs.len > 0);
        const size: i32 = @intCast(std.mem.indexOfMax(u64, &usual.sizes));
        const left: u16 = @intCast(std.mem.indexOfMax(u64, &usual.lefts));
        const right: u16 = @intCast(std.mem.indexOfMax(u64, &usual.rights));
        assert(left < insets);
        assert(right < insets);
        const counted = usual.sizes[@intCast(size)] > 0;
        const up = if (counted) book.normal_size - size else 0; // All headings: as they are
        for (paragraphs) |*p| {
            const largest: i32 = book.size_scales.len - 1;
            p.look.size = @intCast(std.math.clamp(p.look.size + up, 0, largest));
            assert(p.look.size < book.size_scales.len);
            p.look.left -|= left;
            p.look.right -|= right;
        }
    }
};

fn test_styles(arena: std.mem.Allocator, sheet: []const u8) !Styles {
    var styles: Styles = try .init(arena);
    assert(!styles.is_of(1));
    styles.add(sheet);
    return styles;
}

test "an element is styled by its tag, the sheets, then its own style, and its parents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var styles = try test_styles(arena.allocator(), "p { font-size: 90%; margin: 0 1em 0 2em }" ++
        ".i { font-style: italic } p.i { font-variant: small-caps } #x { text-align: center }" ++
        ".gone { display: none } .off { list-style: none outside; quotes: none }");
    try std.testing.expect(styles.by_id);
    const attributes = " class='i' id='x' style='font-weight: 700'";
    const tag: xml.Tag = .{ .name = "p", .attributes = attributes, .self_closing = false };
    const said = styles.of(&tag, &.{ .italic = false, .alignment = .right });
    const style: Style = .of(&.{ .left = 1, .rem = 0.5 }, &said);
    try std.testing.expect(style.italic and style.bold and style.small_caps);
    try std.testing.expectEqual(book.Look.Alignment.center, style.alignment);
    try std.testing.expectApproxEqAbs(@as(f32, 0.45), style.rem, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.9), style.left, 0.001); // Its own ems
    const gone: xml.Tag = .{ .name = "p", .attributes = " class='gone'", .self_closing = false };
    try std.testing.expect(styles.of(&gone, &.{}).hidden.?);
    const off: xml.Tag = .{ .name = "ul", .attributes = " class='off'", .self_closing = false };
    try std.testing.expectEqual(Marks.none, styles.of(&off, &.{}).marks.?);
    try std.testing.expect(!styles.of(&off, &.{}).quoted.?);
}

test "sizes, lengths and the shorthands are read as CSS gives them" {
    var said: Said = .{};
    said.declare("font: italic bold 12px/1.4 serif; padding: 1em; margin-left: 10%");
    try std.testing.expect(said.italic.? and said.bold.?);
    try std.testing.expectEqual(Length{ .root = 0.75 }, said.size.?);
    try std.testing.expectEqual(Length{ .own = 1 }, said.padding_left.?);
    try std.testing.expectApproxEqAbs(@as(f32, 3), said.margin_left.?.root, 0.001);
    said.declare("font: normal 1.2em serif; margin: auto; font-size: 3; FONT-SIZE: Larger");
    try std.testing.expect(!said.italic.? and !said.bold.?);
    try std.testing.expectEqual(Length{ .own = 1.2 }, said.size.?);
    try std.testing.expectApproxEqAbs(@as(f32, 3), said.margin_left.?.root, 0.001);
    try std.testing.expect(length_of("-") == null);
    try std.testing.expect(length_of("1e9em") == null);
}

test "a head's sheets are found in order, another medium's and an alternate's left out" {
    var head: Head = .{ .t = .{ .data = "<html><head><link rel='stylesheet' href='a.css'/>" ++
        "<style media='print'>.p{}</style><style>.a{}</style>" ++
        "<link rel='alternate stylesheet' href='b.css'/><link rel='Stylesheet' href='c.css'/>" ++
        "</head><body><style>.late{}</style></body></html>" } };
    try std.testing.expectEqualStrings("a.css", head.next().?.file);
    try std.testing.expectEqualStrings(".a{}", head.next().?.text);
    try std.testing.expectEqualStrings("c.css", head.next().?.file);
    try std.testing.expect(head.next() == null);
}

test "the size and margins most of a book is set at are the reader's own" {
    var usual: Usual = .{};
    var paragraphs = [_]book.Paragraph{
        .{ .text = "body", .look = .{ .size = 0, .left = 20 } },
        .{ .text = "a letter", .look = .{ .size = 0, .left = 50 } },
        .{ .text = "Title", .look = .{ .size = 3 } },
    };
    usual.count(&paragraphs[0].look, 1000);
    usual.count(&paragraphs[1].look, 100);
    usual.settle(&paragraphs);
    try std.testing.expectEqual(@as(u8, book.normal_size), paragraphs[0].look.size);
    try std.testing.expectEqual(@as(u16, 0), paragraphs[0].look.left);
    try std.testing.expectEqual(@as(u16, 30), paragraphs[1].look.left);
    try std.testing.expectEqual(@as(u8, 4), paragraphs[2].look.size);
    try std.testing.expectEqual(@as(u16, 0), paragraphs[2].look.left);
}

test "a chapter's rules are bounded, and rules tried on its elements over a book" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..rules_max + 9) |i| try text.print(alloc, ".c{d}{{quotes:none}}", .{i});
    var styles = try test_styles(alloc, text.items);
    try std.testing.expectEqual(@as(u32, rules_max), styles.count);
    styles.tests_left = rules_max;
    const first: xml.Tag = .{ .name = "p", .attributes = " class='c1'", .self_closing = false };
    const second: xml.Tag = .{ .name = "p", .attributes = " class='c2'", .self_closing = false };
    try std.testing.expect(!styles.of(&first, &.{}).quoted.?);
    try std.testing.expect(styles.of(&second, &.{}).quoted == null); // None left to try
    try std.testing.expect(!styles.of(&first, &.{}).quoted.?); // Known already
    try std.testing.expect(styles.room(text_bytes_max + 1) == null);
}
