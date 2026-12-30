//! Style sheets (CSS 2.1) read for what a book's text and its SVGs are styled by
//! (render/svg_style.zig): a sheet's rules, those that match an element in the order they
//! apply, and their declarations. What the values mean is each reader's own, as is where
//! rules are kept and how much of them.
//!
//! Rules of simple selectors (5.2: a type, `.class`, `#id`, `*`, together, in groups) are
//! read; a selector of any other kind and an at-rule are passed over, as a reader that
//! doesn't support them does (4.1.7). `!important` is read off and not weighed (6.4.2).
//! All of it is the file's own bytes, borrowed, and may be damaged anyhow.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");

/// The most classes a selector names at once.
const selector_classes_max = 4;
/// Specificity (6.4.3) as one number: an id counts past any count of classes a selector
/// here has, a class past any count of types.
const specificity_id = 100;
const specificity_class = 10;
const specificity_type = 1;

comptime {
    assert(selector_classes_max * specificity_class < specificity_id);
    assert(specificity_type < specificity_class);
}

/// An element as selectors see it.
pub const Element = struct {
    name: []const u8,
    attributes: []const u8,
};

/// A simple selector (5.2): a type or `*`, an id, and classes, each when given.
pub const Selector = struct {
    name: ?[]const u8 = null,
    id: ?[]const u8 = null,
    classes: [selector_classes_max][]const u8 = undefined,
    class_count: u32 = 0,

    /// A selector as written: null for one of any other kind (a combinator, a
    /// pseudo-class, an attribute's).
    // Assertions: it reads the file's own style, which may hold anything.
    fn of(text: []const u8) ?Selector {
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

    // Assertions: it reads the file's own markup, which may hold anything.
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

/// A rule: its selector, and its declarations' text (`Declarations`).
pub const Rule = struct {
    selector: Selector,
    declarations: []const u8,
};

/// Selectors written together, comma-separated, and the declarations they share (5.2.1).
pub const Group = struct {
    selectors: []const u8,
    declarations: []const u8,

    pub fn each(group: *const Group) Selectors {
        return .{ .texts = std.mem.splitScalar(u8, group.selectors, ',') };
    }
};

/// A group's selectors, one after another: those of a kind not read are passed over.
pub const Selectors = struct {
    texts: std.mem.SplitIterator(u8, .scalar),

    pub fn next(selectors: *Selectors) ?Selector {
        // Bounded: each is further through the text
        while (selectors.texts.next()) |text| {
            if (Selector.of(std.mem.trim(u8, text, xml.whitespace))) |selector| return selector;
        }
        return null;
    }
};

/// The rules of a style sheet's `text`, a group at a time, in the order they're written;
/// at-rules, their blocks with them, passed over.
pub const Groups = struct {
    text: []const u8,
    at: u32 = 0,

    pub fn next(groups: *Groups) ?Group {
        const text = groups.text;
        assert(text.len <= std.math.maxInt(u32));
        assert(groups.at <= text.len);
        // Bounded: each pass moves past an at-rule, or ends
        while (groups.at < text.len) {
            const at = skip_space_and_comments(text, groups.at);
            groups.at = at;
            if (at >= text.len) return null;
            if (text[at] == '@') {
                groups.at = at_rule_end(text, at);
                assert(groups.at > at);
                continue;
            }
            const brace = std.mem.indexOfScalarPos(u8, text, at, '{') orelse {
                groups.at = @intCast(text.len);
                return null;
            };
            const open: u32 = @intCast(brace);
            const close = block_end(text, open);
            assert(close > open);
            groups.at = close;
            // Inside its braces, or to the text's end where it never closes
            const closed = text[close - 1] == '}' and close - 1 > open;
            const inside_end = if (closed) close - 1 else close;
            return .{ .selectors = text[at..open], .declarations = text[open + 1 .. inside_end] };
        }
        return null;
    }
};

pub const Declaration = struct { name: []const u8, value: []const u8 };

/// The declarations of a rule, or of a `style` attribute: `name: value; ...`.
pub const Declarations = struct {
    text: []const u8,
    at: u32 = 0,

    pub fn next(declarations: *Declarations) ?Declaration {
        const text = declarations.text;
        assert(declarations.at <= text.len);
        // Bounded: each pass moves past a declaration
        while (declarations.at < text.len) {
            const start = declarations.at;
            const end = std.mem.indexOfScalarPos(u8, text, start, ';') orelse text.len;
            declarations.at = @intCast(@min(end + 1, text.len));
            assert(declarations.at > start);
            const written = text[start..end];
            const colon = std.mem.indexOfScalar(u8, written, ':') orelse continue;
            const said = written[colon + 1 ..];
            const value = said[0 .. std.mem.indexOf(u8, said, "!important") orelse said.len];
            return .{
                .name = std.mem.trim(u8, written[0..colon], xml.whitespace),
                .value = std.mem.trim(u8, value, xml.whitespace),
            };
        }
        return null;
    }
};

/// Which of `rules` match `element`, in the order they apply, each over the one before:
/// from the least specific, the later of two alike after the earlier (6.4.1). In `room`,
/// which holds one a rule.
pub fn matching(rules: []const Rule, element: Element, room: []u32) []const u32 {
    assert(room.len >= rules.len);
    var count: u32 = 0;
    for (rules, 0..) |*rule, index| {
        if (!rule.selector.matches(element)) continue;
        room[count] = @intCast(index);
        count += 1;
    }
    std.sort.insertion(u32, room[0..count], rules, less_specific); // Keeps equals' order
    assert(count <= rules.len);
    return room[0..count];
}

fn less_specific(rules: []const Rule, left: u32, right: u32) bool {
    assert(left < rules.len);
    assert(right < rules.len);
    return rules[left].selector.specificity() < rules[right].selector.specificity();
}

/// Whether `word` is one of the white-space-separated words of `words`.
fn has_word(words: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, words, " \t\r\n");
    while (it.next()) |own| {
        if (std.mem.eql(u8, own, word)) return true;
    }
    return false;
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

test "a sheet's rules are read past comments and at-rules, to a block never closed" {
    var groups: Groups = .{ .text = "/* made */ @import url(a.css); " ++
        "@media print { .x { color: red } } h1, .a.b, g > p, p:hover { margin: 0 } " ++
        "#c { color: red" };
    const first = groups.next().?;
    var selectors = first.each();
    try std.testing.expectEqualStrings("h1", selectors.next().?.name.?);
    try std.testing.expectEqual(@as(u32, 2), selectors.next().?.class_count);
    try std.testing.expect(selectors.next() == null); // The rest aren't simple
    try std.testing.expectEqualStrings(" margin: 0 ", first.declarations);
    const last = groups.next().?;
    try std.testing.expectEqualStrings(" color: red", last.declarations);
    try std.testing.expect(groups.next() == null);
}

test "rules apply from the least specific, the later of two alike last" {
    var groups: Groups = .{ .text = "#a{} .b{} p{} .c{} *{} .d{}" };
    var rules: [6]Rule = undefined;
    for (&rules) |*rule| {
        const group = groups.next().?;
        var selectors = group.each();
        rule.* = .{ .selector = selectors.next().?, .declarations = group.declarations };
    }
    var room: [6]u32 = undefined;
    const element: Element = .{ .name = "p", .attributes = " id='a' class='c b'" };
    const order = matching(&rules, element, &room);
    try std.testing.expectEqualSlices(u32, &.{ 4, 2, 1, 3, 0 }, order);
}

test "declarations are read without their importance, one without a colon passed over" {
    var declarations: Declarations = .{ .text = "color; a : b !important ;; c:;d:e" };
    const want = [_]Declaration{
        .{ .name = "a", .value = "b" }, .{ .name = "c", .value = "" },
        .{ .name = "d", .value = "e" },
    };
    for (want) |expected| {
        const read = declarations.next().?;
        try std.testing.expectEqualStrings(expected.name, read.name);
        try std.testing.expectEqualStrings(expected.value, read.value);
    }
    try std.testing.expect(declarations.next() == null);
}
