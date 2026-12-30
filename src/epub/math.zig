//! A chapter's formulas (MathML Core and MathML 3, 3), read as a line of text: powers
//! raised, indices lowered, and what a formula's layout would show written with signs,
//! a fraction as "a/b", a root as "√(a)", a fence's brackets round what it holds. It
//! follows a formula's elements as they open and close and says what each step shows;
//! the chapter's builder puts it there.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const unicode = @import("../text/unicode.zig");
const xml = @import("../base/xml.zig");
const spacing = @import("spacing.zig");

/// What an element is to a line of text.
const Kind = enum {
    row, // Its parts one after the other: `mrow`, `math`, `mstyle`, any not named here
    identifier, // `mi`, `mn`: a name or a number
    operator, // `mo`
    text, // `mtext`, `ms`: words, spaced as written
    table, // `mtable` and its rows and cells: apart, spaced as written
    raised, // `msup`, `mover`: a base, then what stands over it
    lowered, // `msub`, `munder`: a base, then what stands under it
    lowered_raised, // `msubsup`, `munderover`: a base, then one of each
    fraction, // `mfrac`
    root, // `msqrt`
    fenced, // `mfenced`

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
    children: u32 = 0, // Opened in it so far
    level: book.Level = .base, // Where it stands: what it closes
    bracketed: bool = false, // In a fraction, in brackets
    /// A fence's, as its attributes give them (MathML 3, 3.3.8).
    close: []const u8 = "",
    separators: []const u8 = "", // Those not shown yet
    separator: []const u8 = "", // The last shown, which shows again when none are left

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

/// Elements open one inside the other that are followed; what's in one deeper is read
/// as a row. Formulas nest a dozen or so deep.
const depth_max = 64;

/// The formula being read, if any.
pub const Math = struct {
    open_elements: [depth_max]Element = undefined,
    depth: u32 = 0, // How many are open, those past `depth_max` counted alone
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
        if (element.bracketed) assert(m.depth > 1); // In a fraction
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
        // "sin x", where "xy" is two names multiplied
        const function = kind == .identifier and trimmed.len > 1 and for (trimmed) |byte| {
            if (!std.ascii.isAlphabetic(byte)) break false;
        } else true;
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
        assert(parent.children > 0); // The one open
        return parent.children > 1 and switch (parent.kind) {
            .row, .root, .fenced, .table => true,
            .raised, .lowered, .lowered_raised, .fraction => false,
            .identifier, .operator, .text => false,
        };
    }
};

/// What becomes of white space in a formula: kept (in words and tables, round a
/// function's name, after an operator between two parts); kept, and what came just
/// before it too (such an operator's own); or dropped.
pub const Space = enum { kept, kept_before, dropped };

const root_open = "\u{221a}(";

/// Where the `index`th child of an element stands (MathML 3, 3.4).
// Assertions: any child of any element has a level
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

/// Whether an operator is set with space round it between two parts (MathML 3, C.4: the
/// operator dictionary's infix relations, sums, products and arrows).
fn is_infix(operator: []const u8) bool {
    assert(operator.len > 0);
    const character = unicode.character_at(operator, 0) orelse return false;
    assert(character.len <= operator.len);
    if (character.len != operator.len) return false; // Longer: a word ("mod", "lim")
    return switch (character.cp) {
        '=', '<', '>', '+', '-', 0xb1, 0xd7, 0xf7 => true, // And ± × ÷
        0x2190...0x21ff => true, // Arrows
        0x2208...0x220d, 0x2212...0x2214, 0x2217...0x2219 => true, // ∈ to ∍, − ∓, ∗ ∘ ∙
        0x2227...0x222a, 0x2234...0x22bf => true, // ∧ ∨ ∩ ∪, and relations from ∴
        0x22c4...0x22ff, 0x2a7d...0x2a98 => true, // Products and relations, ⩽ ⩾ among them
        else => false,
    };
}

test "a fence's separators run on with their last, and none are none" {
    var fenced: Element = .{ .kind = .fenced, .separators = ";\u{b7}" };
    for ([_][]const u8{ ";", "\u{b7}", "\u{b7}" }) |want| {
        try std.testing.expectEqualStrings(want, fenced.next_separator());
    }
    var plain: Element = .{ .kind = .fenced };
    try std.testing.expectEqualStrings("", plain.next_separator());
}
