//! A chapter's formulas (MathML Core and MathML 3, 3), read as a line of text: powers raised,
//! indices lowered, and what a formula's layout would show written with signs, a fraction as
//! "a/b", a root as "√(a)", a fence's brackets round what it holds. It follows a formula's
//! elements as they open and close and says what each step shows, for the chapter's builder.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const unicode = @import("../text/unicode.zig");
const xml = @import("../base/xml.zig");
const spacing = @import("spacing.zig");

/// What an element is to a line of text.
const Kind = enum {
    /// Its parts one after the other: `mrow`, `math`, `mstyle`, any `kinds` doesn't name.
    row,
    /// A name or a number.
    identifier,
    operator,
    /// Words, spaced as written.
    text,
    /// A table, its rows and its cells: apart, spaced as written.
    table,
    /// A base, then what stands over it.
    raised,
    /// A base, then what stands under it.
    lowered,
    /// A base, then one under and one over it.
    lowered_raised,
    fraction,
    root,
    fenced,

    fn of(name: []const u8) Kind {
        return kinds.get(name) orelse .row;
    }

    /// Whether one is read as a unit beside a fraction's bar, needing no brackets.
    fn stands_alone(kind: Kind) bool {
        return switch (kind) {
            .identifier, .operator, .text, .root, .fenced => true,
            .raised, .lowered, .lowered_raised => true,
            .row, .table, .fraction => false,
        };
    }
};

const kinds = std.StaticStringMap(Kind).initComptime(.{
    .{ "mi", .identifier },          .{ "mn", .identifier },
    .{ "mo", .operator },            .{ "mtext", .text },
    .{ "ms", .text },                .{ "mtable", .table },
    .{ "mtr", .table },              .{ "mtd", .table },
    .{ "msup", .raised },            .{ "mover", .raised },
    .{ "msub", .lowered },           .{ "munder", .lowered },
    .{ "msubsup", .lowered_raised }, .{ "munderover", .lowered_raised },
    .{ "mfrac", .fraction },         .{ "msqrt", .root },
    .{ "mfenced", .fenced },
});

/// An element open in the formula.
const Element = struct {
    kind: Kind,
    /// Opened in it so far.
    children: u32 = 0,
    /// Where it stands: what it closes.
    level: book.Level = .base,
    /// In a fraction, in brackets.
    bracketed: bool = false,
    /// A fence's, as its attributes give them (MathML 3, 3.3.8).
    close: []const u8 = "",
    /// A fence's separators not shown yet.
    separators: []const u8 = "",
    /// The last shown, which shows again when none are left.
    separator: []const u8 = "",

    /// The separator before a fence's next child, the first aside.
    fn next_separator(e: *Element) []const u8 {
        assert(e.kind == .fenced);
        var characters = unicode.Characters{ .text = e.separators };
        if (characters.next()) |_| {
            e.separator = e.separators[0..characters.at];
            e.separators = e.separators[characters.at..];
            assert(e.separator.len > 0);
        }
        return e.separator;
    }
};

/// What a step into an element shows: a sign after what came before it, and one before
/// what's in it; and the level its text is at.
pub const Opening = struct {
    after: []const u8 = "",
    before: [2][]const u8 = .{ "", "" },
    level: book.Level = .base,
};

/// What a step out of one shows after it, in order, each closing one its opening showed,
/// and the level its text was at.
pub const Closing = struct {
    after: [2][]const u8 = .{ "", "" },
    level: book.Level = .base,
};

/// Elements open one inside the other that are followed, more than a formula nests; what's in
/// one deeper is read as a row.
const depth_max = 64;

/// The formula being read, if any.
pub const Math = struct {
    open_elements: [depth_max]Element = undefined,
    /// How many are open, those past `depth_max` counted alone.
    depth: u32 = 0,
    /// The last text was an operator between two parts, or a function's name: the space
    /// written after it stays.
    spaced: bool = false,

    pub fn inside(m: *const Math) bool {
        return m.depth > 0;
    }

    /// Steps into the element `tag` opens. `alloc` keeps its attributes, as decoded,
    /// while it's open.
    pub fn open(m: *Math, alloc: std.mem.Allocator, tag: *const xml.Tag) !Opening {
        assert(m.inside() or std.mem.eql(u8, tag.name, "math"));
        m.depth += 1;
        if (m.depth > depth_max) return .{};
        var element: Element = .{ .kind = .of(tag.name) };
        var shown: Opening = .{};
        if (m.depth > 1) {
            const parent = &m.open_elements[m.depth - 2];
            const index = parent.children;
            parent.children += 1;
            element.level = level_in(parent.kind, index);
            if (parent.kind == .fraction) {
                if (index == 1) shown.after = "/";
                element.bracketed = !element.kind.stands_alone();
                if (element.bracketed) shown.before[0] = "(";
            }
            if (parent.kind == .fenced and index > 0) {
                shown.after = parent.next_separator();
            }
        }
        switch (element.kind) {
            .root => shown.before[1] = root_open,
            .fenced => {
                shown.before[1] = try fence(alloc, tag, "open", "(");
                element.close = try fence(alloc, tag, "close", ")");
                element.separators = try fence(alloc, tag, "separators", ",");
            },
            .row, .identifier, .operator, .text, .table => {},
            .raised, .lowered, .lowered_raised, .fraction => {},
        }
        shown.level = element.level;
        if (element.bracketed) assert(m.depth > 1);
        m.open_elements[m.depth - 1] = element;
        return shown;
    }

    /// Steps out of the element opened last.
    pub fn close(m: *Math) Closing {
        assert(m.inside());
        defer m.depth -= 1;
        if (m.depth > depth_max) return .{};
        const element = m.open_elements[m.depth - 1];
        if (element.kind != .fenced) assert(element.close.len == 0);
        return .{
            .after = .{
                if (element.kind == .root) ")" else element.close,
                if (element.bracketed) ")" else "",
            },
            .level = element.level,
        };
    }

    /// What becomes of the white space in `written`, text just read, its entities
    /// decoded. Most is the formula's markup, not its text (MathML 3, 2.1.7).
    pub fn space_in(m: *Math, written: []const u8) Space {
        assert(m.inside());
        const kind: Kind = if (m.depth > depth_max) .row else m.open_elements[m.depth - 1].kind;
        if (kind == .text or kind == .table) {
            m.spaced = false;
            return .kept;
        }
        const trimmed = std.mem.trim(u8, written, spacing.whitespace);
        if (trimmed.len == 0) {
            defer m.spaced = false;
            return if (m.spaced) .kept else .dropped;
        }
        const between = kind == .operator and m.follows_a_part() and is_infix(trimmed);
        const function = kind == .identifier and is_function_name(trimmed);
        m.spaced = between or function;
        if (between) assert(!function);
        if (between) return .kept_before;
        return if (function) .kept else .dropped;
    }

    /// Whether the element open is in a row, with something before it there.
    fn follows_a_part(m: *const Math) bool {
        assert(m.depth <= depth_max);
        if (m.depth < 2) return false;
        const parent = m.open_elements[m.depth - 2];
        assert(parent.children > 0);
        return parent.children > 1 and switch (parent.kind) {
            .row, .root, .fenced, .table => true,
            .raised, .lowered, .lowered_raised, .fraction => false,
            .identifier, .operator, .text => false,
        };
    }
};

/// What becomes of white space in a formula.
pub const Space = enum {
    /// In words and tables, and after a function's name or an operator between two parts.
    kept,
    /// Kept, and what came just before it too: an operator's, between two parts.
    kept_before,
    dropped,
};

/// Whether an identifier is a function's name ("sin"), set with space after it: a variable's
/// is one letter.
fn is_function_name(identifier: []const u8) bool {
    if (identifier.len < 2) return false;
    return for (identifier) |byte| {
        if (!std.ascii.isAlphabetic(byte)) break false;
    } else true;
}

const root_open = "\u{221a}(";

/// Where the `index`th child of an element stands (MathML 3, 3.4).
fn level_in(parent: Kind, index: u32) book.Level {
    if (index == 0) return .base;
    return switch (parent) {
        .raised => .raised,
        .lowered => .lowered,
        .lowered_raised => if (index == 1) .lowered else .raised,
        .row, .identifier, .operator, .text, .table, .fraction, .root, .fenced => .base,
    };
}

/// A fence's attribute, decoded and without white space, or what it is by default.
fn fence(
    alloc: std.mem.Allocator,
    tag: *const xml.Tag,
    name: []const u8,
    default: []const u8,
) ![]const u8 {
    assert(default.len > 0);
    assert(std.mem.eql(u8, tag.name, "mfenced"));
    const written = xml.attribute(tag.attributes, name) orelse return default;
    return std.mem.trim(u8, try xml.decoded(alloc, written), spacing.whitespace);
}

/// Whether an operator is set with space round it between two parts: one of the operator
/// dictionary's infix relations, sums, products and arrows (MathML 3, C.4).
fn is_infix(operator: []const u8) bool {
    assert(operator.len > 0);
    const character = unicode.character_at(operator, 0) orelse return false;
    assert(character.len <= operator.len);
    const is_word = character.len != operator.len;
    if (is_word) return false;
    return switch (character.cp) {
        '=', '<', '>', '+', '-', '±', '×', '÷' => true,
        '←'...'⇿' => true,
        '∈'...'∍', '−'...'∔', '∗'...'∙' => true,
        '∧'...'∪', '∴'...'⊿' => true,
        '⋄'...'⋿', '⩽'...'⪘' => true,
        else => false,
    };
}

test "relations, sums, products and arrows are set with space round them, words aren't" {
    for ([_][]const u8{ "=", "+", "×", "→", "∈", "−", "∩", "≤", "⋅", "⩾" }) |infix| {
        try std.testing.expect(is_infix(infix));
    }
    for ([_][]const u8{ "mod", "lim", "∑", "!", "(", "∂" }) |other| {
        try std.testing.expect(!is_infix(other));
    }
}

test "a function's name is letters, more than one" {
    try std.testing.expect(is_function_name("sin"));
    for ([_][]const u8{ "x", "12", "x1" }) |other| {
        try std.testing.expect(!is_function_name(other));
    }
}

test "a fence's separators run on with their last, and none are none" {
    var fenced: Element = .{ .kind = .fenced, .separators = ";\u{b7}" };
    for ([_][]const u8{ ";", "\u{b7}", "\u{b7}" }) |want| {
        try std.testing.expectEqualStrings(want, fenced.next_separator());
    }
    var plain: Element = .{ .kind = .fenced };
    try std.testing.expectEqualStrings("", plain.next_separator());
}
