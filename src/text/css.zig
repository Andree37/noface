//! Style sheets (CSS 2.1) read for what a book's text and its SVGs are styled by
//! (render/svg_style.zig): a sheet's rules, those that match an element in the order they
//! apply, and their declarations. What the values mean is each reader's own, as is where
//! rules are kept and how much of them.
//!
//! Rules of simple selectors (5.2: a type, `.class`, `#id`, `*`, together, in groups) are
//! read; a selector of any other kind and an at-rule are passed over, as a reader that
//! doesn't support them does (4.1.7). `!important` is read off and not weighed (6.4.2).
//! A comment may stand anywhere (4.1.9), what's in one or in a string (4.3.7) never read
//! as the sheet's own: every search here goes round both (`find`).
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

/// An element as selectors see it, its id and classes found once for all of them.
pub const Element = struct {
    name: []const u8,
    attributes: []const u8,
    id: ?[]const u8,
    classes: []const u8,

    // Assertions: it reads the file's own markup, which may hold anything.
    pub fn of(name: []const u8, attributes: []const u8) Element {
        return .{
            .name = name,
            .attributes = attributes,
            .id = xml.attribute(attributes, "id"),
            .classes = xml.attribute(attributes, "class") orelse "",
        };
    }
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
    fn matches(selector: *const Selector, element: *const Element) bool {
        assert(selector.class_count <= selector_classes_max);
        if (selector.name) |name| {
            if (!std.mem.eql(u8, name, element.name)) return false;
        }
        if (selector.id) |id| {
            const own = element.id orelse return false;
            if (!std.mem.eql(u8, id, own)) return false;
        }
        for (selector.classes[0..selector.class_count]) |class| {
            if (!has_word(element.classes, class)) return false;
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

/// Selectors written together, comma-separated, and the declarations they share (5.2.1).
pub const Group = struct {
    selectors: []const u8,
    declarations: []const u8,

    pub fn each(group: *const Group) Selectors {
        return .{ .text = group.selectors };
    }
};

/// A group's selectors, one after another: those of a kind not read are passed over.
pub const Selectors = struct {
    text: []const u8,
    at: u32 = 0,

    pub fn next(selectors: *Selectors) ?Selector {
        const text = selectors.text;
        assert(selectors.at <= text.len);
        // Bounded: each pass moves past a selector
        while (selectors.at < text.len) {
            const start = selectors.at;
            const end = find(text, start, ",");
            selectors.at = @min(end + 1, @as(u32, @intCast(text.len)));
            assert(selectors.at > start);
            const written = bare(text[start..end]) orelse continue;
            if (Selector.of(written)) |selector| return selector;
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
        // A byte order mark, before all else, is no part of its first rule
        if (groups.at == 0) groups.at = @intCast(text.len - xml.without_mark(text).len);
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
            const open = find(text, at, "{");
            if (open == text.len) {
                groups.at = open;
                return null;
            }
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

/// White space (CSS 2.1, 4.1.1), a form feed among it, which XML's isn't.
pub const whitespace = " \t\r\n\x0c";

/// Whether a sheet is for a screen, by its element's `media` (CSS 2.1, 7.2.1): one of
/// those it lists, or none listed. Another's (print's) isn't read, nor one that asks more
/// of the screen.
// Assertions: it reads the book's own attribute, which may hold anything.
pub fn for_screens(attributes: []const u8) bool {
    const media = xml.attribute(attributes, "media") orelse return true;
    if (std.mem.trim(u8, media, whitespace).len == 0) return true;
    var listed = std.mem.splitScalar(u8, media, ',');
    while (listed.next()) |written| {
        const medium = std.mem.trim(u8, written, whitespace);
        if (std.ascii.eqlIgnoreCase(medium, "all")) return true;
        if (std.ascii.eqlIgnoreCase(medium, "screen")) return true;
    }
    return false;
}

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
            const end = find(text, start, ";");
            declarations.at = @min(end + 1, @as(u32, @intCast(text.len)));
            assert(declarations.at > start);
            const written = text[start..end];
            const colon = find(written, 0, ":");
            if (colon == written.len) continue;
            const name = bare(written[0..colon]) orelse continue;
            const said = bare(written[colon + 1 ..]) orelse continue;
            const value = said[0 .. std.mem.indexOf(u8, said, "!important") orelse said.len];
            return .{ .name = name, .value = std.mem.trim(u8, value, whitespace) };
        }
        return null;
    }
};

/// Puts in `order` the places of the rules, each its selector in `selectors`, in the order
/// they apply, each over the one before: from the least specific, the later of two alike
/// after the earlier (6.4.1). Once a sheet, not once an element: a book has thousands of
/// both.
pub fn sort(selectors: []const Selector, order: []u32) void {
    assert(order.len == selectors.len);
    for (order, 0..) |*place, index| place.* = @intCast(index);
    std.sort.block(u32, order, selectors, less_specific); // Keeps equals' order
    if (order.len > 1) assert(!less_specific(selectors, order[order.len - 1], order[0]));
}

fn less_specific(selectors: []const Selector, left: u32, right: u32) bool {
    assert(left < selectors.len);
    assert(right < selectors.len);
    return selectors[left].specificity() < selectors[right].specificity();
}

/// The places of the rules that match an element, in the order they apply, as `sort` put
/// them.
pub const Matching = struct {
    selectors: []const Selector,
    order: []const u32,
    element: *const Element,
    at: u32 = 0,

    pub fn next(matching: *Matching) ?u32 {
        assert(matching.order.len == matching.selectors.len);
        while (matching.at < matching.order.len) {
            const place = matching.order[matching.at];
            matching.at += 1;
            assert(place < matching.selectors.len);
            if (matching.selectors[place].matches(matching.element)) return place;
        }
        return null;
    }
};

/// The work of matching `rules_count` rules to `element`, counted in rules matched to one
/// with as many bytes of classes and id as most have: each rule may read all of them.
pub fn matching_work(rules_count: u32, element: *const Element) u64 {
    const id_bytes = if (element.id) |id| id.len else 0;
    const each = 1 + (@as(u64, element.classes.len) + id_bytes) / names_bytes;
    const work = rules_count * each;
    assert(work >= rules_count);
    return work;
}
/// Not a limit: the classes and id most elements have are shorter.
const names_bytes = 64;

/// Whether `word` is one of the white-space-separated words of `words`.
fn has_word(words: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, words, whitespace);
    while (it.next()) |own| {
        if (std.mem.eql(u8, own, word)) return true;
    }
    return false;
}

fn name_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte >= 0x80;
}

/// Where the first byte of `text` from `from` on that's one of `wanted` is, outside its
/// comments and strings: its end for none.
fn find(text: []const u8, from: u32, wanted: []const u8) u32 {
    assert(text.len <= std.math.maxInt(u32));
    assert(from <= text.len);
    var at = from;
    // Bounded: each pass moves past a byte, a comment or a string
    while (at < text.len) {
        const byte = text[at];
        if (std.mem.indexOfScalar(u8, wanted, byte) != null) return at;
        at = switch (byte) {
            '/' => comment_end(text, at) orelse at + 1,
            '"', '\'' => string_end(text, at),
            else => at + 1,
        };
    }
    return @intCast(text.len);
}

/// Past the comment that opens at `at`, to the text's end if it never closes: null when
/// none does.
fn comment_end(text: []const u8, at: u32) ?u32 {
    assert(at < text.len);
    if (!std.mem.startsWith(u8, text[at..], "/*")) return null;
    const end = std.mem.indexOfPos(u8, text, at + 2, "*/") orelse return @intCast(text.len);
    return @intCast(end + 2);
}

/// Past the string that opens at `at`; one never closed ends with its line (4.2).
fn string_end(text: []const u8, at: u32) u32 {
    const quote = text[at];
    assert(quote == '"' or quote == '\'');
    var end = at + 1;
    while (end < text.len) : (end += 1) {
        if (text[end] == '\\') {
            end += 1; // An escaped quote, or line end, is the string's
        } else if (text[end] == quote or text[end] == '\n') {
            return end + 1;
        }
    }
    return @intCast(text.len);
}

/// `text` without the white space and comments round it: null when a comment stands
/// inside, between parts of it, as almost none does.
fn bare(text: []const u8) ?[]const u8 {
    const start = skip_space_and_comments(text, 0);
    var end = start;
    while (end < text.len) {
        end = switch (text[end]) {
            '/' => if (comment_end(text, end) != null) break else end + 1,
            '"', '\'' => string_end(text, end),
            else => end + 1,
        };
    }
    assert(end >= start);
    if (skip_space_and_comments(text, end) < text.len) return null;
    return std.mem.trim(u8, text[start..end], whitespace);
}

/// Past white space and CSS comments (`/* */`).
fn skip_space_and_comments(text: []const u8, from: u32) u32 {
    var at = from;
    // Bounded: each pass moves past a comment, or ends
    while (at < text.len) {
        const past = std.mem.indexOfNonePos(u8, text, at, whitespace) orelse text.len;
        at = @intCast(past);
        if (at == text.len) break;
        at = comment_end(text, at) orelse break;
    }
    assert(at >= from);
    assert(at <= text.len);
    return at;
}

/// Past an at-rule (CSS 2.1, 4.1.5): to its `;`, or past its block.
fn at_rule_end(text: []const u8, at: u32) u32 {
    assert(at < text.len);
    assert(text[at] == '@');
    const end = find(text, at, ";{");
    if (end == text.len) return end;
    return if (text[end] == '{') block_end(text, end) else end + 1;
}

/// Past the block that opens at `open`, its nested blocks within it.
fn block_end(text: []const u8, open: u32) u32 {
    assert(open < text.len);
    assert(text[open] == '{');
    var depth: u32 = 0;
    var at = open;
    // Bounded: each pass moves past a brace
    while (at < text.len) : (at += 1) {
        at = find(text, at, "{}");
        if (at == text.len) break;
        if (text[at] == '{') depth += 1 else depth -= 1;
        if (depth == 0) return at + 1;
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
    var selectors: [6]Selector = undefined;
    for (&selectors) |*selector| {
        const group = groups.next().?;
        var each = group.each();
        selector.* = each.next().?;
    }
    var order: [6]u32 = undefined;
    sort(&selectors, &order);
    const element: Element = .of("p", " id='a' class='c b'");
    var matching: Matching = .{ .selectors = &selectors, .order = &order, .element = &element };
    for ([_]u32{ 4, 2, 1, 3, 0 }) |place| try std.testing.expectEqual(place, matching.next().?);
    try std.testing.expect(matching.next() == null);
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

test "comments and strings may stand anywhere, what's in them never the sheet's own" {
    var groups: Groups = .{ .text = "\u{feff}@charset \"a;{\"; .a /* , .x */, .b/* */ .c, " ++
        "/**/ .d" ++
        "{ /* one */ color: red /* } */; /* display: none; */ q: \"};\\\"/*\"; " ++
        "m: 1 /* two */ 2; n/**/: 'x } .e { r: s /* never closed" };
    const first = groups.next().?;
    var selectors = first.each();
    try std.testing.expectEqualStrings("a", selectors.next().?.classes[0]);
    try std.testing.expectEqualStrings("d", selectors.next().?.classes[0]); // .b .c is no such
    try std.testing.expect(selectors.next() == null);
    var declarations: Declarations = .{ .text = first.declarations };
    const color = declarations.next().?;
    try std.testing.expectEqualStrings("color", color.name);
    try std.testing.expectEqualStrings("red", color.value);
    const quoted = declarations.next().?;
    try std.testing.expectEqualStrings("\"};\\\"/*\"", quoted.value);
    try std.testing.expectEqualStrings("n", declarations.next().?.name); // `m` is passed over
    try std.testing.expect(declarations.next() == null);
    try std.testing.expect(groups.next() == null); // The string took its line's end
}

test "a sheet is a screen's when its media says so, or nothing" {
    for ([_][]const u8{ "", "media=''", "media='ALL'", "media='print, screen'" }) |attributes| {
        try std.testing.expect(for_screens(attributes));
    }
    for ([_][]const u8{ "media='print'", "media='screen and (color)'" }) |attributes| {
        try std.testing.expect(!for_screens(attributes));
    }
}

test "a form feed is white space, as a line break is" {
    var it: Declarations = .{ .text = "\x0c color:\x0cred\x0c;" };
    const declaration = it.next().?;
    try std.testing.expectEqualStrings("color", declaration.name);
    try std.testing.expectEqualStrings("red", declaration.value);
}
