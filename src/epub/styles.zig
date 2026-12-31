//! How a chapter's elements are styled (CSS 2.1): by the sheets it links and holds, read
//! by text/css.zig, and the element's own `style`, over what HTML gives its tag; then
//! inherited down the markup (6.2). Only what a reader leaves to the book is read: slant,
//! weight, small capitals, size against the text round it, alignment, how far in a block
//! is set, what's hidden, and a list's and a quotation's marks. The reader's own settings
//! decide the rest, justified text too, and the size and margins most of the book is set
//! at are the reader's (`Usual`).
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
const memory = @import("../base/memory.zig");
const paths = @import("paths.zig");
const zip = @import("zip.zig");
const InlineSvg = @import("inline_svg.zig").InlineSvg;

/// The most a chapter's sheets hold together: InDesign's and calibre's take some tens
/// of kilobytes.
const text_bytes_max = 1 << 20;
/// The most of their rules kept, each selector of a group one.
const rules_max = 4096;
/// The most kinds of element (tag, classes, and the ids and attributes rules name), and
/// the most places of them, a chapter's styles are kept for.
const known_max = 4096;
/// The most places of rules kept as those that pick a kind of element, over all kinds.
const picked_max = 1 << 16;
/// The most attributes its rules ask for by name: `data-type`, `hidden`, a few.
const attributes_max = 16;
/// The most sheets a chapter's head has read: books link one or two.
const sheets_max = 64;
/// The most sheets' files looked for over a book, each among all its files.
const book_files_max = 4096;
/// The most sheet text read over a book, its chapters linking different ones.
const book_bytes_max = 16 << 20;
/// The most rules tried on elements over a book: each kind of element tries them once.
const book_tests_max = 4_000_000;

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

/// A property's value said of an element: one of its own, or its parent's.
fn Own(comptime T: type) type {
    return union(enum) { inherited, value: T };
}

/// What `text` says of a property whose values `read` reads: null when it's none.
fn read_own(comptime T: type, text: []const u8, read: *const fn ([]const u8) ?T) ?Own(T) {
    if (is_inherited(text)) return .inherited;
    return .{ .value = read(text) orelse return null };
}

/// The value the property has in an element said `said` of it, its parent's `inherited`.
fn settled(comptime T: type, said: ?Own(T), inherited: T) T {
    return switch (said orelse return inherited) {
        .inherited => inherited,
        .value => |value| value,
    };
}

/// Whether `value` asks for the parent's (6.2.1; `unset`, CSS Cascading 4, 7.3, does the
/// same of a property that's inherited, as those asked of here are).
fn is_inherited(value: []const u8) bool {
    return is(value, "inherit") or is(value, "unset");
}

/// What's said of an element, by its tag, the sheets or its `style`: null for nothing.
pub const Said = struct {
    italic: ?Own(bool) = null,
    bold: ?Own(bool) = null,
    small_caps: ?Own(bool) = null,
    size: ?Length = null,
    alignment: ?Own(book.Look.Alignment) = null,
    margin_left: ?Length = null,
    margin_right: ?Length = null,
    padding_left: ?Length = null,
    padding_right: ?Length = null,
    space_before: ?u8 = null, // By its tag alone, in tenths of a line
    space_after: ?u8 = null,
    hidden: ?bool = null,
    marks: ?Own(Marks) = null,
    quoted: ?Own(bool) = null, // Whether `<q>` shows its marks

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
            .font_style => said.italic = read_own(bool, value, is_italic) orelse said.italic,
            .font_weight => said.bold = read_own(bool, value, is_bold) orelse said.bold,
            .font_variant => {
                said.small_caps = read_own(bool, value, is_small_caps) orelse said.small_caps;
            },
            .font_size => said.size = size_of(value) orelse said.size,
            .text_align => {
                const read = read_own(book.Look.Alignment, value, alignment_of);
                said.alignment = read orelse said.alignment;
            },
            .margin => set_sides(value, &said.margin_left, &said.margin_right),
            .padding => set_sides(value, &said.padding_left, &said.padding_right),
            .margin_left => said.margin_left = length_of(value) orelse said.margin_left,
            .margin_right => said.margin_right = length_of(value) orelse said.margin_right,
            .padding_left => said.padding_left = length_of(value) orelse said.padding_left,
            .padding_right => said.padding_right = length_of(value) orelse said.padding_right,
            .display => said.hidden = is_hidden(value) orelse said.hidden,
            .list_style => said.marks = read_own(Marks, value, marks_of) orelse said.marks,
            .quotes => said.quoted = read_own(bool, value, is_quoted) orelse said.quoted,
        }
    }

    /// `font` (15.8): its words before the size, the size, then a family, not read. What it
    /// leaves out starts over; without a size it's no font, and says nothing.
    // Assertions: it reads the book's own style, which may hold anything.
    fn set_font(said: *Said, value: []const u8) void {
        if (is_inherited(value)) {
            said.italic = .inherited;
            said.bold = .inherited;
            said.small_caps = .inherited;
            said.size = inherited_size;
            return;
        }
        var italic = false;
        var bold = false;
        var small_caps = false;
        var words = std.mem.tokenizeAny(u8, value, css.whitespace);
        while (words.next()) |word| {
            const slash = std.mem.indexOfScalar(u8, word, '/') orelse word.len;
            if (size_of(word[0..slash])) |size| {
                said.italic = .{ .value = italic };
                said.bold = .{ .value = bold };
                said.small_caps = .{ .value = small_caps };
                said.size = size;
                return;
            }
            if (is(word, "normal")) continue;
            italic = is_italic(word) orelse italic;
            bold = is_bold(word) orelse bold;
            small_caps = is_small_caps(word) orelse small_caps;
        }
    }

    /// The left and right of a shorthand's one to four sides (8.3).
    // Assertions: it reads the book's own style, which may hold anything.
    fn set_sides(value: []const u8, left: *?Length, right: *?Length) void {
        var words = std.mem.tokenizeAny(u8, value, css.whitespace);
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

/// `display` (9.2.4): whether its element makes no box, or one of any other kind CSS has
/// for it.
// Assertions: it reads the book's own style, which may hold anything.
fn is_hidden(value: []const u8) ?bool {
    if (is(value, "none")) return true;
    if (std.ascii.startsWithIgnoreCase(value, "table")) return false;
    const shown = [_][]const u8{
        "block",     "inline",  "inline-block", "inline-table", "list-item",
        "run-in",    "flex",    "inline-flex",  "grid",         "inline-grid",
        "flow-root", "initial", "contents",
    };
    for (shown) |word| if (is(value, word)) return false;
    return null;
}

/// `quotes` (12.3.1): strings, or none.
fn is_quoted(value: []const u8) ?bool {
    if (is(value, "none")) return false;
    if (is(value, "auto")) return true;
    if (value.len == 0) return null;
    return if (value[0] == '"' or value[0] == '\'') true else null;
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
    var words = std.mem.tokenizeAny(u8, value, css.whitespace);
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

/// The size of the text round it.
const inherited_size: Length = .{ .own = 1 };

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
    if (is_inherited(value)) return inherited_size;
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

/// Past any size or margin a page has: a number past it is damage. Those under it stay
/// finite in every unit, added and multiplied.
const number_most = 1e15;

/// A number (4.3.1), however many digits it's written in.
fn number_of(text: []const u8) ?f32 {
    if (std.mem.indexOfNone(u8, text, "+-.0123456789") != null) return null;
    const number = std.fmt.parseFloat(f32, text) catch return null; // None in no text
    assert(!std.math.isNan(number)); // Of digits alone
    if (@abs(number) > number_most) return null;
    assert(std.math.isFinite(number));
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
        style.italic = settled(bool, said.italic, parent.italic);
        style.bold = settled(bool, said.bold, parent.bold);
        style.small_caps = settled(bool, said.small_caps, parent.small_caps);
        style.alignment = settled(book.Look.Alignment, said.alignment, parent.alignment);
        style.space_before = said.space_before orelse parent.space_before;
        style.space_after = said.space_after orelse parent.space_after;
        style.marks = settled(Marks, said.marks, parent.marks);
        style.quoted = settled(bool, said.quoted, parent.quoted);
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

/// An element as the rules see it, with prints of what decides which match it: its kind,
/// of what's its own, and its path, of what it's in too.
pub const Placed = struct { element: css.Element, kind: u64, path: u64 };

/// Some of the places in `Styles.picked`.
const Range = struct { start: u32, count: u32 };

/// The rules of the chapter being read, and what they say of each kind of element.
pub const Styles = struct {
    /// What the sheets' text is read into, let go of when a chapter's sheets change.
    memory: std.heap.FixedBufferAllocator,
    selectors: []css.Selector, // Each rule's
    said: []Said, // What each rule says
    order: []u32, // They apply in, once a chapter's are all there (`settle`)
    count: u32 = 0,
    /// The sheets' texts, in `memory`, in the order they apply.
    sheets: [sheets_max][]const u8 = undefined,
    sheet_count: u32 = 0,
    /// They again, in the book's memory, once an SVG needs them (`kept_sheets`).
    kept: ?[]const []const u8 = null,
    /// Whether what an element is in decides any rule.
    nested: bool = false,
    /// The ids, and the values of attributes, rules name, hashed: only an element with one
    /// of them, or in one, may be styled otherwise than others of its tag and classes, in
    /// the same.
    named: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// The attributes rules name: elements are told apart by having them.
    attributes: [attributes_max][]const u8 = undefined,
    attribute_count: u32 = 0,
    /// The rules whose subject each kind of element is, in the order they apply: a place
    /// it's new in has only those to try.
    picks: std.AutoHashMapUnmanaged(u64, Range) = .empty,
    picked: []u32,
    picked_count: u32 = 0,
    /// What the rules say of the element at each path.
    known: std.AutoHashMapUnmanaged(u64, Said) = .empty,
    /// Which sheets the rules are of: a chapter with the same ones keeps them.
    key: u64 = 0,
    bytes_left: u32 = book_bytes_max,
    tests_left: u32 = book_tests_max,
    files_left: u32 = book_files_max,

    /// None yet, in `alloc`, which outlives the book's reading.
    pub fn init(alloc: std.mem.Allocator) error{OutOfMemory}!Styles {
        var styles: Styles = .{
            .memory = .init(try alloc.alloc(u8, text_bytes_max)),
            .selectors = try alloc.alloc(css.Selector, rules_max),
            .said = try alloc.alloc(Said, rules_max),
            .order = try alloc.alloc(u32, rules_max),
            .picked = try alloc.alloc(u32, picked_max),
        };
        try styles.picks.ensureTotalCapacity(alloc, known_max);
        try styles.known.ensureTotalCapacity(alloc, known_max);
        try styles.named.ensureTotalCapacity(alloc, rules_max);
        assert(styles.count == 0);
        assert(styles.order.len == styles.selectors.len);
        return styles;
    }

    /// The rules of the sheets the chapter `xhtml`, in the folder `dir`, names among
    /// `files` or holds, unless they're the chapter before's: as most of a book's
    /// are. One that isn't in the book, or is damaged, or past the room for them, is
    /// passed over.
    pub fn read(
        styles: *Styles,
        xhtml: []const u8,
        dir: []const u8,
        files: []const zip.Entry,
        scratch: *memory.Budget,
    ) void {
        assert(files.len <= std.math.maxInt(u16)); // An archive's count of files is 16 bits
        defer assert(styles.count <= rules_max);
        const at = scratch.mark();
        defer scratch.rewind(at);
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(dir);
        var named: Sheets = .{ .t = .{ .data = xhtml } };
        for (0..sheets_max) |_| switch (named.next() orelse break) {
            inline .file, .text => |said, kind| {
                hasher.update(@tagName(kind));
                hasher.update(said);
            },
        };
        if (styles.is_of(hasher.final())) return;
        var head: Sheets = .{ .t = .{ .data = xhtml } };
        for (0..sheets_max) |_| switch (head.next() orelse break) {
            .file => |href| {
                if (!styles.take_file()) continue;
                const path = paths.resolve(scratch.allocator(), dir, href) catch continue;
                const entry = zip.find(files, path) orelse continue;
                const memory_left = styles.room(@intCast(entry.size)) orelse continue;
                styles.add(zip.read(memory_left, &entry) catch continue);
            },
            .text => |text| {
                const memory_left = styles.room(@intCast(text.len)) orelse continue;
                styles.add(memory_left.dupe(u8, text) catch continue);
            },
        };
        styles.settle();
    }

    /// Whether the rules are those of the sheets `key` stands for: when not, there are
    /// none now, theirs to be added.
    fn is_of(styles: *Styles, key: u64) bool {
        assert(styles.count <= rules_max);
        if (styles.key == key) return true;
        styles.memory.reset();
        styles.count = 0;
        styles.sheet_count = 0;
        styles.kept = null;
        styles.nested = false;
        styles.attribute_count = 0;
        styles.named.clearRetainingCapacity();
        styles.known.clearRetainingCapacity();
        styles.picks.clearRetainingCapacity();
        styles.picked_count = 0;
        styles.key = key;
        assert(styles.known.count() == 0);
        return false;
    }

    /// Whether another sheet's file may be looked for: counted, while the book's last.
    fn take_file(styles: *Styles) bool {
        assert(styles.files_left <= book_files_max);
        if (styles.files_left == 0) return false;
        styles.files_left -= 1;
        return true;
    }

    /// Room for a sheet of `size` bytes, while the chapter's and the book's lasts.
    fn room(styles: *Styles, size: u32) ?std.mem.Allocator {
        if (size > styles.bytes_left) return null;
        if (size > styles.memory.buffer.len - styles.memory.end_index) return null;
        styles.bytes_left -= size;
        assert(styles.bytes_left <= book_bytes_max);
        return styles.memory.allocator();
    }

    /// The rules of a sheet's `text`, which stays in `room`, after those before; those
    /// that say nothing read here are left out, as most do.
    fn add(styles: *Styles, text: []const u8) void {
        assert(styles.known.count() == 0); // Before any element
        assert(styles.sheet_count < sheets_max); // No more are asked for
        styles.sheets[styles.sheet_count] = text;
        styles.sheet_count += 1;
        var groups: css.Groups = .{ .text = text };
        while (groups.next()) |group| {
            var said: Said = .{};
            said.declare(group.declarations);
            if (std.meta.eql(said, Said{})) continue;
            var selectors = group.each();
            while (selectors.next()) |selector| {
                if (styles.count == rules_max) return;
                if (!styles.take_names(&selector)) continue;
                styles.selectors[styles.count] = selector;
                styles.said[styles.count] = said;
                styles.count += 1;
                if (selector.nested()) styles.nested = true;
            }
        }
        assert(styles.count <= rules_max);
    }

    /// The ids and attributes `selector` names, among those rules do: whether there was
    /// room for them.
    fn take_names(styles: *Styles, selector: *const css.Selector) bool {
        var parts = selector.parts();
        while (parts.next()) |part| {
            if (part.attribute) |attribute| {
                if (!styles.take_attribute(attribute.name)) return false;
                if (attribute.value) |value| {
                    if (!styles.take_name(hash_of(attribute.name, value))) return false;
                }
            }
            if (part.id) |id| {
                if (!styles.take_name(hash_of("#", id))) return false;
            }
        }
        assert(styles.known.count() == 0);
        return true;
    }

    fn take_name(styles: *Styles, name: u64) bool {
        assert(styles.named.count() <= rules_max);
        if (styles.named.contains(name)) return true;
        if (styles.named.count() == rules_max) return false;
        styles.named.putAssumeCapacity(name, {});
        assert(styles.named.count() > 0);
        return true;
    }

    fn take_attribute(styles: *Styles, name: []const u8) bool {
        assert(name.len > 0);
        assert(styles.attribute_count <= attributes_max);
        for (styles.attributes[0..styles.attribute_count]) |known| {
            if (std.mem.eql(u8, known, name)) return true;
        }
        if (styles.attribute_count == attributes_max) return false;
        styles.attributes[styles.attribute_count] = name;
        styles.attribute_count += 1;
        return true;
    }

    /// The chapter's sheets, as an SVG written into it is styled by them: copied into
    /// `alloc`, the book's memory, once for the chapters that share them.
    pub fn kept_sheets(
        styles: *Styles,
        alloc: std.mem.Allocator,
    ) error{OutOfMemory}![]const []const u8 {
        assert(styles.sheet_count <= sheets_max);
        if (styles.kept) |kept| return kept;
        const sheets = try alloc.alloc([]const u8, styles.sheet_count);
        for (sheets, styles.sheets[0..styles.sheet_count]) |*copy, text| {
            assert(text.len <= text_bytes_max);
            copy.* = try alloc.dupe(u8, text);
        }
        styles.kept = sheets;
        return sheets;
    }

    /// The chapter's sheets are all added: its elements may be styled.
    fn settle(styles: *Styles) void {
        assert(styles.count <= rules_max);
        css.sort(styles.selectors[0..styles.count], styles.order[0..styles.count]);
        if (styles.count == 0) assert(!styles.nested);
    }

    /// The element `tag` opens, in one whose path is `parent`: 0 for none.
    pub fn placed(styles: *const Styles, tag: *const xml.Tag, parent: u64) Placed {
        assert(styles.count <= rules_max);
        assert(styles.order.len == styles.selectors.len);
        if (styles.count == 0) { // None to see its id or classes
            const plain: css.Element = .{
                .name = tag.name,
                .attributes = tag.attributes,
                .id = null,
                .classes = "",
            };
            return .{ .element = plain, .kind = 0, .path = 0 };
        }
        const element: css.Element = .of(tag.name, tag.attributes);
        // Each part's length or number with it, so no two elements' run together the same
        var hasher = std.hash.Wyhash.init(element.name.len);
        hasher.update(element.name);
        hasher.update(std.mem.asBytes(&@as(u32, @intCast(element.classes.len))));
        hasher.update(element.classes);
        if (element.id) |id| {
            const name = hash_of("#", id);
            if (styles.named.contains(name)) hasher.update(std.mem.asBytes(&name));
        }
        for (styles.attributes[0..styles.attribute_count], 0..) |attribute, index| {
            const value = css.attribute_of(element.attributes, attribute) orelse continue;
            hasher.update(std.mem.asBytes(&@as(u32, @intCast(index))));
            // A value no rule names tells it from none: a book's links each have their own
            const name = hash_of(attribute, value);
            if (styles.named.contains(name)) hasher.update(std.mem.asBytes(&name));
        }
        const kind = hasher.final();
        const path = if (styles.nested) std.hash.int(parent ^ std.hash.int(kind)) else kind;
        return .{ .element = element, .kind = kind, .path = path };
    }

    /// What's said of `opened`, in `ancestors`, the outermost first: by HTML of its tag,
    /// `usual`, then the sheets, then its own `style` (6.4.1).
    pub fn of(
        styles: *Styles,
        opened: *const Placed,
        ancestors: []const css.Element,
        usual: *const Said,
    ) Said {
        const by_rules = styles.by_rules_of(opened, ancestors);
        var said = usual.with(&by_rules);
        const attributes = opened.element.attributes;
        if (xml.attribute(attributes, "style")) |own| said.declare(own);
        assert(styles.count <= rules_max);
        return said;
    }

    /// `element` to be matched with the rules at the places in `order`: charged for them.
    /// Null when no more may be tried over the book.
    fn matching(
        styles: *Styles,
        element: *const css.Element,
        ancestors: []const css.Element,
        order: []const u32,
    ) ?css.Matching {
        assert(order.len <= styles.count);
        const work = css.matching_work(@intCast(order.len), element);
        if (work > styles.tests_left) return null;
        styles.tests_left -= @intCast(work);
        assert(styles.tests_left <= book_tests_max);
        return .{
            .selectors = styles.selectors[0..styles.count],
            .order = order,
            .element = element,
            .ancestors = ancestors,
            .work_left = styles.tests_left,
        };
    }

    /// The places of the rules whose subject `opened` is, in the order they apply, found
    /// once for its kind while there's room to keep them: null when no more may be tried.
    fn picks_of(styles: *Styles, opened: *const Placed) ?[]const u32 {
        assert(styles.picked_count <= picked_max);
        if (styles.picks.get(opened.kind)) |range| {
            return styles.picked[range.start..][0..range.count];
        }
        const order = styles.order[0..styles.count];
        const start = styles.picked_count;
        if (order.len > picked_max - start) return order; // Any of them may pick it
        if (styles.picks.count() == known_max) return order;
        var trying = styles.matching(&opened.element, &.{}, order) orelse return null;
        while (trying.next_subject()) |place| {
            styles.picked[styles.picked_count] = place;
            styles.picked_count += 1;
        }
        styles.tests_left = trying.work_left;
        const count = styles.picked_count - start;
        assert(count <= order.len);
        styles.picks.putAssumeCapacity(opened.kind, .{ .start = start, .count = count });
        return styles.picked[start..][0..count];
    }

    /// What the sheets say of it: kept, as a book's elements are of a few kinds, in a few
    /// places.
    fn by_rules_of(
        styles: *Styles,
        opened: *const Placed,
        ancestors: []const css.Element,
    ) Said {
        if (styles.count == 0) return .{};
        if (styles.known.get(opened.path)) |said| return said;
        assert(styles.count <= rules_max);
        const picks = styles.picks_of(opened) orelse return .{};
        var said: Said = .{};
        var trying = styles.matching(&opened.element, ancestors, picks) orelse return .{};
        while (trying.next()) |index| said = said.with(&styles.said[index]);
        assert(trying.work_left <= styles.tests_left);
        styles.tests_left = trying.work_left;
        if (styles.known.count() < known_max) styles.known.putAssumeCapacity(opened.path, said);
        assert(styles.known.count() <= known_max);
        return said;
    }
};

/// The print of a `value` of `name`, an attribute, or "#" for an id.
fn hash_of(name: []const u8, value: []const u8) u64 {
    assert(name.len > 0);
    return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, name), value);
}

/// A chapter's sheets, in the order its markup gives them (HTML, 4.2.4 and 4.2.6): a file
/// linked, or a `<style>`'s text. An SVG's in it are its own.
const Sheets = struct {
    t: xml.Tokenizer,
    svg: ?InlineSvg = null,
    late: bool = false, // The body is being read, for the sheets in it
    in_style: bool = false,

    const Sheet = union(enum) { file: []const u8, text: []const u8 };

    // Assertions: it reads the book's own markup, which may hold anything.
    fn next(head: *Sheets) ?Sheet {
        // Bounded: each token moves on through the markup
        while (head.t.next()) |token| if (head.svg) |*open| {
            if (open.ends(token)) head.svg = null;
        } else switch (token) {
            .open => |tag| {
                if (std.mem.eql(u8, tag.name, "body") and !head.late) {
                    if (!head.has_more()) return null;
                    head.late = true;
                }
                if (std.mem.eql(u8, tag.name, "svg") and !tag.self_closing) {
                    head.svg = .{ .start = head.t.token_start };
                    continue;
                }
                if (!css.for_screens(tag.attributes)) continue;
                if (std.mem.eql(u8, tag.name, "style")) head.in_style = !tag.self_closing;
                if (!std.mem.eql(u8, tag.name, "link")) continue;
                const relation = xml.attribute(tag.attributes, "rel") orelse continue;
                if (!is(std.mem.trim(u8, relation, css.whitespace), "stylesheet")) continue;
                return .{ .file = xml.attribute(tag.attributes, "href") orelse continue };
            },
            .close => |name| if (std.mem.eql(u8, name, "style")) {
                head.in_style = false;
            },
            .text => |text| if (head.in_style and text.len > 0) return .{ .text = text },
        };
        return null;
    }

    /// Whether a `<style>` comes later: in a chapter's body one hardly ever does, and
    /// looking for one takes far less than reading all its markup for it.
    fn has_more(head: *const Sheets) bool {
        const markup = head.t.data;
        var at = head.t.position;
        assert(at <= markup.len);
        // Bounded: each is further through the markup
        while (std.mem.indexOfScalarPos(u8, markup, at, '<')) |open| {
            assert(open >= at);
            at = @intCast(open + 1);
            const end = std.mem.indexOfAnyPos(u8, markup, at, xml.whitespace ++ "<>/") orelse
                markup.len;
            const name = markup[at..end];
            const start = if (std.mem.lastIndexOfScalar(u8, name, ':')) |colon| colon + 1 else 0;
            if (std.mem.eql(u8, name[start..], "style")) return true;
            at = @intCast(end);
        }
        return false;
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

/// What `styles` says of the element `tag` opens, in none.
fn test_said(styles: *Styles, tag: *const xml.Tag, usual: *const Said) Said {
    assert(!styles.nested);
    const element = styles.placed(tag, 0);
    assert(element.path == element.kind);
    return styles.of(&element, &.{}, usual);
}

fn test_styles(arena: std.mem.Allocator, sheet: []const u8) !Styles {
    var styles: Styles = try .init(arena);
    assert(!styles.is_of(1));
    styles.add(sheet);
    styles.settle();
    return styles;
}

test "an element is styled by its tag, the sheets, then its own style, and its parents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var styles = try test_styles(arena.allocator(), "p { font-size: 90%; margin: 0 1em 0 2em }" ++
        ".i { font-style: italic } p.i { font-variant: small-caps } #x { text-align: center }" ++
        ".gone { display: none } .off { list-style: none outside; quotes: none }");
    try std.testing.expectEqual(@as(u32, 1), styles.named.count());
    const attributes = " class='i' id='x' style='font-weight: 700'";
    const tag: xml.Tag = .{ .name = "p", .attributes = attributes, .self_closing = false };
    const usual: Said = .{ .italic = .{ .value = false }, .alignment = .{ .value = .right } };
    const said = test_said(&styles, &tag, &usual);
    const style: Style = .of(&.{ .left = 1, .rem = 0.5 }, &said);
    try std.testing.expect(style.italic and style.bold and style.small_caps);
    try std.testing.expectEqual(book.Look.Alignment.center, style.alignment);
    try std.testing.expectApproxEqAbs(@as(f32, 0.45), style.rem, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.9), style.left, 0.001); // Its own ems
    const gone: xml.Tag = .{ .name = "p", .attributes = " class='gone'", .self_closing = false };
    try std.testing.expect(test_said(&styles, &gone, &.{}).hidden.?);
    const off: xml.Tag = .{ .name = "ul", .attributes = " class='off'", .self_closing = false };
    try std.testing.expectEqual(Marks.none, test_said(&styles, &off, &.{}).marks.?.value);
    try std.testing.expect(!test_said(&styles, &off, &.{}).quoted.?.value);
}

test "sizes, lengths and the shorthands are read as CSS gives them" {
    var said: Said = .{};
    said.declare("font: italic bold 12px/1.4 serif; padding: 1em; margin-left: 10%");
    try std.testing.expect(said.italic.?.value and said.bold.?.value);
    try std.testing.expectEqual(Length{ .root = 0.75 }, said.size.?);
    try std.testing.expectEqual(Length{ .own = 1 }, said.padding_left.?);
    try std.testing.expectApproxEqAbs(@as(f32, 3), said.margin_left.?.root, 0.001);
    said.declare("font: normal 1.2em serif; margin: auto; font-size: 3; FONT-SIZE: Larger");
    try std.testing.expect(!said.italic.?.value and !said.bold.?.value);
    try std.testing.expectEqual(Length{ .own = 1.2 }, said.size.?);
    try std.testing.expectApproxEqAbs(@as(f32, 3), said.margin_left.?.root, 0.001);
    try std.testing.expect(length_of("-") == null);
    try std.testing.expect(length_of("1e9em") == null);
}

test "a chapter's sheets are found in order, another medium's and an alternate's left out" {
    var head: Sheets = .{ .t = .{ .data = "<html><head><link rel='stylesheet' href='a.css'/>" ++
        "<style media='print'>.p{}</style><style>.a{}</style>" ++
        "<link rel='alternate stylesheet' href='b.css'/><link rel='Stylesheet' href='c.css'/>" ++
        "</head><body><svg><style>.own{}</style></svg><style>.late{}</style></body></html>" } };
    try std.testing.expectEqualStrings("a.css", head.next().?.file);
    try std.testing.expectEqualStrings(".a{}", head.next().?.text);
    try std.testing.expectEqualStrings("c.css", head.next().?.file);
    try std.testing.expectEqualStrings(".late{}", head.next().?.text);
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
    styles.tests_left = rules_max + 1; // All of them, then the one that picks it
    const first: xml.Tag = .{ .name = "p", .attributes = " class='c1'", .self_closing = false };
    const second: xml.Tag = .{ .name = "p", .attributes = " class='c2'", .self_closing = false };
    try std.testing.expect(!test_said(&styles, &first, &.{}).quoted.?.value);
    try std.testing.expect(test_said(&styles, &second, &.{}).quoted == null); // None left to try
    try std.testing.expect(!test_said(&styles, &first, &.{}).quoted.?.value); // Known already
    try std.testing.expect(styles.room(text_bytes_max + 1) == null);
}

test "a value asking for the parent's is its, and what's no value says nothing" {
    const parent: Style = .{ .italic = true, .bold = true, .alignment = .right, .rem = 1.2 };
    var said: Said = .{ .italic = .{ .value = false }, .alignment = .{ .value = .center } };
    said.declare("font-style: inherit; text-align: inherit; font-size: inherit");
    const same: Style = .of(&parent, &said);
    try std.testing.expect(same.italic and same.bold);
    try std.testing.expectEqual(book.Look.Alignment.right, same.alignment);
    try std.testing.expectEqual(parent.rem, same.rem);
    said = .{ .bold = .{ .value = false }, .size = .{ .root = 2 } };
    said.declare("font: inherit");
    try std.testing.expectEqual(parent, Style.of(&parent, &said));
    said.declare("font: caption; display: none; display: foo; quotes: none; quotes: 3");
    try std.testing.expectEqual(parent.rem, Style.of(&parent, &said).rem);
    try std.testing.expect(said.hidden.? and !said.quoted.?.value);
    said.declare("display: table-cell");
    try std.testing.expect(!said.hidden.?);
}

test "an element's own id costs nothing where no rule names it, long classes what they take" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var styles = try test_styles(alloc, "#cover{text-align:center} .i{font-style:italic}");
    const spent = book_tests_max - styles.tests_left;
    try std.testing.expectEqual(@as(u32, 0), spent);
    for (0..100) |i| {
        const attributes = try std.fmt.allocPrint(alloc, " class='i' id='p{d}'", .{i});
        const tag: xml.Tag = .{ .name = "p", .attributes = attributes, .self_closing = false };
        try std.testing.expect(test_said(&styles, &tag, &.{}).italic.?.value);
    }
    try std.testing.expectEqual(book_tests_max - styles.count - 1, styles.tests_left);
    const cover: xml.Tag = .{
        .name = "p",
        .attributes = " class='i' id='cover'",
        .self_closing = false,
    };
    try std.testing.expect(test_said(&styles, &cover, &.{}).alignment != null);
    const before = styles.tests_left;
    const letters: [6400]u8 = @splat('x');
    const long = try std.mem.concat(alloc, u8, &.{ " class='", &letters, "'" });
    const tag: xml.Tag = .{ .name = "p", .attributes = long, .self_closing = false };
    _ = test_said(&styles, &tag, &.{});
    try std.testing.expect(before - styles.tests_left > 100 * styles.count);
}

test "a number is read however long it's written, and one past any page isn't" {
    try std.testing.expectApproxEqAbs(@as(f32, 4.0 / 3.0), number_of("1.3333333333333333").?, 1e-6);
    try std.testing.expectEqual(@as(?f32, null), number_of(&@as([60]u8, @splat('9'))));
    try std.testing.expectEqual(@as(?f32, null), number_of(""));
}

test "an element is styled by what it's in, each place of it known by its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var styles = try test_styles(arena.allocator(), ".q p { font-style: italic } " ++
        "#x > p, [data-type='x'] p { font-weight: bold } p { text-align: center }");
    const tag: xml.Tag = .{ .name = "p", .attributes = "", .self_closing = false };
    const cases = [_]struct { []const u8, bool, bool }{
        .{ "", false, false },
        .{ " class='q'", true, false },
        .{ " id='x'", false, true },
        .{ " id='y'", false, false },
        .{ " data-type='x'", false, true },
        .{ " data-type='y'", false, false },
    };
    for (0..2) |_| for (cases) |case| { // Known, the second time
        const round: xml.Tag = .{ .name = "div", .attributes = case[0], .self_closing = false };
        const outer = styles.placed(&round, 0);
        const inner = styles.placed(&tag, outer.path);
        const said = styles.of(&inner, &.{outer.element}, &.{});
        try std.testing.expectEqual(case[1], said.italic != null);
        try std.testing.expectEqual(case[2], said.bold != null);
        try std.testing.expect(said.alignment != null);
    };
    try std.testing.expectEqual(@as(u32, 5), styles.known.count()); // An id none names is none
}

test "what no rule tells apart is one kind: links to anywhere, where one asks for a link" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var styles = try test_styles(alloc, "a[href] { font-style: italic } " ++
        "a[href='#top'] { font-weight: bold } a#x { quotes: none }");
    for (0..2 * known_max) |i| {
        const attributes = try std.fmt.allocPrint(alloc, " href='#n{d}'", .{i});
        const tag: xml.Tag = .{ .name = "a", .attributes = attributes, .self_closing = false };
        const said = test_said(&styles, &tag, &.{});
        try std.testing.expect(said.italic != null and said.bold == null);
    }
    try std.testing.expectEqual(@as(u32, 1), styles.picks.count());
    const top: xml.Tag = .{ .name = "a", .attributes = " href='#top'", .self_closing = false };
    try std.testing.expect(test_said(&styles, &top, &.{}).bold != null);
    const class: xml.Tag = .{ .name = "a", .attributes = " class='#x'", .self_closing = false };
    try std.testing.expect(test_said(&styles, &class, &.{}).quoted == null);
}

test "the markup is searched once for a late sheet, whatever its prefix" {
    var bodies: Sheets = .{ .t = .{ .data = "<body><body><p/><h:style>.a{}</h:style>" } };
    try std.testing.expectEqualStrings(".a{}", bodies.next().?.text);
    try std.testing.expect(bodies.late);
    var none: Sheets = .{ .t = .{ .data = "<body><styled/><p title='style'>style</p>" } };
    try std.testing.expect(none.next() == null);
}
