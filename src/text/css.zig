//! Style sheets (CSS 2.1): a sheet's rules, those that match an element in the order they
//! apply, and their declarations. Selectors of a type, classes, an id and attributes, in
//! others or children of them (5.5, 5.6), are read, and `@media` for screens; all else is
//! passed over (4.1.7). The text is borrowed from the book.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");

/// The most classes a selector names at once.
const selector_classes_max = 4;
/// The most attributes a selector asks for at once.
const selector_attributes_max = 4;
/// The most simple selectors one selector is of, each inside the one before.
const selector_parts_max = 16;
/// The most bytes of a selector before its last part, read again each time that matches.
const around_bytes_max = 1024;
/// The most `@media` blocks read inside each other.
const media_depth_max = 8;
/// Specificity (6.4.3) as one number, an id past any count of classes, a class of types.
const specificity_id = 1 << 16;
const specificity_class = 1 << 8;
const specificity_type = 1;

comptime {
    const classes_and_attributes_max = selector_classes_max + selector_attributes_max;
    assert(selector_parts_max * classes_and_attributes_max * specificity_class < specificity_id);
    assert(selector_parts_max * specificity_type < specificity_class);
}

/// An element as selectors see it, its id and classes found once for all of them.
pub const Element = struct {
    name: []const u8,
    attributes: []const u8,
    id: ?[]const u8,
    classes: []const u8,

    pub fn of(name: []const u8, attributes: []const u8) Element {
        return .{
            .name = name,
            .attributes = attributes,
            .id = xml.attribute(attributes, "id"),
            .classes = xml.attribute(attributes, "class") orelse "",
        };
    }
};

/// An attribute a selector asks for (5.8): of `value`, or any when null.
const Attribute = struct {
    name: []const u8,
    value: ?[]const u8,

    /// One as written between its brackets: null for a kind not read (`~=`, `|=`).
    fn of(text: []const u8) ?Attribute {
        const equals = std.mem.indexOfScalar(u8, text, '=') orelse text.len;
        const name = std.mem.trim(u8, text[0..equals], whitespace);
        if (!is_name(name)) return null;
        if (equals == text.len) return .{ .name = name, .value = null };
        const value = std.mem.trim(u8, text[equals + 1 ..], whitespace);
        if (is_name(value)) return .{ .name = name, .value = value };
        if (value.len < 2) return null;
        const quote = value[0];
        if (quote != '"' and quote != '\'') return null;
        const inside = value[1 .. value.len - 1];
        if (value[value.len - 1] != quote) return null;
        if (std.mem.indexOfAny(u8, inside, "\"'\\") != null) return null;
        return .{ .name = name, .value = inside };
    }
};

/// The value of the attribute written `name`, prefix and all (CSS Namespaces 3, 5.3).
pub fn attribute_of(attributes: []const u8, name: []const u8) ?[]const u8 {
    assert(name.len > 0);
    var all: xml.Attributes = .{ .text = attributes };
    while (all.next()) |one| {
        assert(one.name.len <= one.written.len);
        if (std.mem.eql(u8, one.written, name)) return one.value;
    }
    return null;
}

fn is_name(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!name_byte(byte)) return false;
    return true;
}

/// A simple selector (5.2): a type or `*`, an id, classes and attributes, each when given.
pub const Simple = struct {
    name: ?[]const u8 = null,
    id: ?[]const u8 = null,
    classes: [selector_classes_max][]const u8 = undefined,
    class_count: u32 = 0,
    attributes: [selector_attributes_max]Attribute = undefined,
    attribute_count: u32 = 0,

    /// One as written: null for a selector of any other kind (a pseudo-class's).
    fn of(text: []const u8) ?Simple {
        if (text.len == 0) return null;
        var selector: Simple = .{};
        var at: u32 = 0;
        while (at < text.len) {
            const lead = text[at];
            const start: u32 = if (lead == '.' or lead == '#') at + 1 else at;
            var end = start;
            while (end < text.len and name_byte(text[end])) end += 1;
            const part = text[start..end];
            if (lead == '*' and at == 0) {
                end = at + 1;
            } else if (lead == '[') {
                end = @intCast(std.mem.indexOfScalarPos(u8, text, at, ']') orelse return null);
                if (selector.attribute_count == selector_attributes_max) return null;
                const attribute = Attribute.of(text[at + 1 .. end]) orelse return null;
                selector.attributes[selector.attribute_count] = attribute;
                selector.attribute_count += 1;
                end += 1;
            } else if (part.len == 0) {
                return null;
            } else if (lead == '.') {
                if (selector.class_count == selector_classes_max) return null;
                selector.classes[selector.class_count] = part;
                selector.class_count += 1;
            } else if (lead == '#') {
                if (selector.id != null) return null;
                selector.id = part;
            } else if (at == 0) {
                selector.name = part;
            } else return null;
            assert(end > at);
            at = end;
        }
        return selector;
    }

    /// Whether `element` has the type, id and classes asked for.
    fn has_names(selector: *const Simple, element: *const Element) bool {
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

    fn specificity(selector: *const Simple) u32 {
        var sum = (selector.class_count + selector.attribute_count) * specificity_class;
        if (selector.id != null) sum += specificity_id;
        if (selector.name != null) sum += specificity_type;
        assert(sum < 2 * specificity_id);
        return sum;
    }
};

/// What a selector says its element is in, as written: empty for nothing.
const Around = struct {
    text: []const u8 = "",
    /// Whether it's the parent (5.6), or any element round it (5.5).
    parent: bool = false,

    /// The last simple selector of it, and what that one is in: null for one not read, or
    /// missing before a `>`.
    fn last(around: *const Around) ?Part {
        const text = around.text;
        assert(text.len > 0);
        var start: u32 = @intCast(text.len);
        while (start > 0) {
            if (text[start - 1] == ']') {
                const open = std.mem.lastIndexOfScalar(u8, text[0..start], '[') orelse return null;
                start = @intCast(open);
            } else if (simple_byte(text[start - 1])) start -= 1 else break;
        }
        const simple = Simple.of(text[start..]) orelse return null;
        const before = std.mem.trimEnd(u8, text[0..start], whitespace);
        if (!std.mem.endsWith(u8, before, ">")) {
            return .{ .simple = simple, .around = .{ .text = before } };
        }
        const parent = std.mem.trimEnd(u8, before[0 .. before.len - 1], whitespace);
        if (parent.len == 0) return null;
        assert(parent.len < text.len);
        return .{ .simple = simple, .around = .{ .text = parent, .parent = true } };
    }
};

/// A simple selector of a selector, and what it's in.
const Part = struct { simple: Simple, around: Around };

fn simple_byte(byte: u8) bool {
    return name_byte(byte) or byte == '.' or byte == '#' or byte == '*';
}

/// A selector (5): the simple one its element matches, and what that is in, every part of
/// it of a kind read.
pub const Selector = struct {
    subject: Simple,
    around: Around,
    specificity: u32,

    /// One as written: null when any part of it is of another kind.
    fn of(text: []const u8) ?Selector {
        if (text.len == 0) return null;
        const whole: Around = .{ .text = text };
        const subject = whole.last() orelse return null;
        if (subject.around.text.len > around_bytes_max) return null;
        var selector: Selector = .{
            .subject = subject.simple,
            .around = subject.around,
            .specificity = subject.simple.specificity(),
        };
        var around = subject.around;
        for (1..selector_parts_max) |_| {
            if (around.text.len == 0) return selector;
            const part = around.last() orelse return null;
            selector.specificity += part.simple.specificity();
            around = part.around;
        }
        return if (around.text.len == 0) selector else null;
    }

    /// Whether what's round an element decides if it matches.
    pub fn nested(selector: *const Selector) bool {
        assert(selector.around.text.len <= around_bytes_max);
        assert(selector.specificity < 2 * selector_parts_max * specificity_id);
        return selector.around.text.len > 0;
    }

    /// Its simple selectors, its subject first.
    pub fn parts(selector: *const Selector) Parts {
        return .{ .simple = selector.subject, .around = selector.around };
    }
};

const Parts = struct {
    simple: ?Simple,
    around: Around,

    pub fn next(parts: *Parts) ?Simple {
        assert(parts.around.text.len <= around_bytes_max);
        const simple = parts.simple orelse return null;
        parts.simple = null;
        if (parts.around.text.len > 0) {
            const part = parts.around.last().?;
            parts.simple = part.simple;
            assert(part.around.text.len < parts.around.text.len);
            parts.around = part.around;
        }
        return simple;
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

/// The rules of a style sheet's `text`, a group at a time, in the order they're written,
/// those in a `@media` for screens among them (7.2.1).
pub const Groups = struct {
    text: []const u8,
    at: u32 = 0,
    /// Where the `@media` blocks open end, each inside the one before.
    media: [media_depth_max]Block = undefined,
    media_count: u32 = 0,

    pub fn of(sheet: []const u8) Groups {
        return .{ .text = xml.without_mark(sheet) };
    }

    /// The text up to the end of the innermost block open, as if it were all there is.
    fn innermost(groups: *const Groups) []const u8 {
        assert(groups.media_count <= media_depth_max);
        if (groups.media_count == 0) return groups.text;
        return groups.text[0..groups.media[groups.media_count - 1].inside_end];
    }

    pub fn next(groups: *Groups) ?Group {
        assert(groups.text.len <= std.math.maxInt(u32));
        assert(groups.at <= groups.text.len);
        while (groups.at < groups.text.len) {
            const text = groups.innermost();
            const at = skip_space_and_comments(text, groups.at);
            groups.at = at;
            if (at >= text.len) {
                if (groups.media_count == 0) return null;
                groups.media_count -= 1;
                groups.at = groups.media[groups.media_count].end;
                assert(groups.at >= at);
                continue;
            }
            if (text[at] == '@') {
                const open = media_open(text, at);
                if (open != null and groups.media_count < media_depth_max) {
                    groups.media[groups.media_count] = block_of(text, open.?);
                    groups.media_count += 1;
                    groups.at = open.? + 1;
                } else groups.at = at_rule_end(text, at);
                assert(groups.at > at);
                continue;
            }
            const open = find(text, at, "{");
            groups.at = open;
            if (open == text.len) continue;
            const rule = block_of(text, open);
            groups.at = rule.end;
            const declarations = text[open + 1 .. rule.inside_end];
            return .{ .selectors = text[at..open], .declarations = declarations };
        }
        return null;
    }
};

/// White space (4.1.1).
pub const whitespace = " \t\r\n\x0c";

/// Whether a sheet is for a screen, by its element's `media` (7.2.1).
pub fn for_screens(attributes: []const u8) bool {
    return lists_screens(xml.attribute(attributes, "media") orelse return true);
}

/// Whether a list of media has the screen in it, or nothing (7.2.1).
fn lists_screens(media: []const u8) bool {
    if (std.mem.trim(u8, media, whitespace).len == 0) return true;
    var listed = std.mem.splitScalar(u8, media, ',');
    while (listed.next()) |written| {
        const medium = std.mem.trim(u8, written, whitespace);
        if (std.ascii.eqlIgnoreCase(medium, "all")) return true;
        if (std.ascii.eqlIgnoreCase(medium, "screen")) return true;
    }
    return false;
}

pub const Declaration = struct {
    name: []const u8,
    value: []const u8,
    /// Over any that isn't, wherever that is (6.4.1, 6.4.2).
    important: bool = false,
};

/// The declarations of a rule, or of a `style` attribute: `name: value; ...`.
pub const Declarations = struct {
    text: []const u8,
    at: u32 = 0,

    pub fn next(declarations: *Declarations) ?Declaration {
        const text = declarations.text;
        assert(declarations.at <= text.len);
        while (declarations.at < text.len) {
            const start = declarations.at;
            const end = find(text, start, ";");
            declarations.at = @min(end + 1, @as(u32, @intCast(text.len)));
            assert(declarations.at > start);
            const written = text[start..end];
            const colon = find(written, 0, ":");
            if (colon == written.len) continue;
            const name = bare(written[0..colon]) orelse continue;
            const said = written[colon + 1 ..];
            const value_end = find(said, 0, "!");
            const value = bare(said[0..value_end]) orelse continue;
            const important = value_end < said.len;
            if (important and !is_important(said[value_end..])) continue;
            return .{ .name = name, .value = value, .important = important };
        }
        return null;
    }
};

/// Whether `priority`, a declaration's end from its `!` on, says it's important (6.4.2).
fn is_important(priority: []const u8) bool {
    assert(priority.len > 0);
    assert(priority[0] == '!');
    const word = bare(priority[1..]) orelse return false;
    return std.ascii.eqlIgnoreCase(word, "important");
}

/// Puts in `order` the places of `selectors`, from the least specific, the later of two
/// alike after the earlier (6.4.1).
pub fn sort(selectors: []const Selector, order: []u32) void {
    assert(order.len == selectors.len);
    for (order, 0..) |*place, index| place.* = @intCast(index);
    std.sort.block(u32, order, selectors, less_specific);
    if (order.len > 1) assert(!less_specific(selectors, order[order.len - 1], order[0]));
}

fn less_specific(selectors: []const Selector, left: u32, right: u32) bool {
    assert(left < selectors.len);
    assert(right < selectors.len);
    return selectors[left].specificity < selectors[right].specificity;
}

/// The places of the rules that match an element, in the order they apply: of all of
/// them, as `sort` put them, or of those among them that may.
pub const Matching = struct {
    selectors: []const Selector,
    order: []const u32,
    element: *const Element,
    /// The elements it's in, the outermost first.
    ancestors: []const Element,
    /// The work left for its ancestors (`matching_work`) and for reading attributes: with
    /// none, no rule that asks for either matches.
    work_left: u32,
    at: u32 = 0,

    pub fn next(matching: *Matching) ?u32 {
        while (matching.next_subject()) |place| {
            assert(matching.at > 0);
            if (matching.is_in(matching.selectors[place].around)) return place;
        }
        return null;
    }

    /// The next whose subject the element is, whatever it's in.
    pub fn next_subject(matching: *Matching) ?u32 {
        assert(matching.order.len <= matching.selectors.len);
        while (matching.at < matching.order.len) {
            const place = matching.order[matching.at];
            matching.at += 1;
            assert(place < matching.selectors.len);
            const subject = &matching.selectors[place].subject;
            if (matching.is_one(subject, matching.element)) return place;
        }
        return null;
    }

    /// Whether `element`, the one matched or one it's in, is one `simple` selects.
    fn is_one(matching: *Matching, simple: *const Simple, element: *const Element) bool {
        if (!simple.has_names(element)) return false;
        assert(simple.attribute_count <= selector_attributes_max);
        for (simple.attributes[0..simple.attribute_count]) |wanted| {
            assert(wanted.name.len > 0);
            const work = 1 + element.attributes.len / names_bytes_usual;
            if (!matching.spend(work)) return false;
            const own = attribute_of(element.attributes, wanted.name) orelse return false;
            const value = wanted.value orelse continue;
            if (!std.mem.eql(u8, own, value)) return false;
        }
        return true;
    }

    fn spend(matching: *Matching, work: u64) bool {
        assert(work > 0);
        const left = matching.work_left;
        const enough = work <= left;
        matching.work_left = if (enough) left - @as(u32, @intCast(work)) else 0;
        assert(matching.work_left <= left);
        return enough;
    }

    /// Whether the element is in what `wanted` says, each part found as near it as it can
    /// be with those asked for as parents right outside one another.
    fn is_in(matching: *Matching, wanted: Around) bool {
        assert(wanted.text.len <= around_bytes_max);
        assert(matching.at > 0);
        if (wanted.text.len == 0) return true;
        var part = wanted.last().?;
        var must_be_next = wanted.parent;
        var left: u32 = @intCast(matching.ancestors.len);
        var last_anywhere: ?struct { part: Part, left: u32 } = null;
        while (left > 0) {
            const ancestor = &matching.ancestors[left - 1];
            if (!matching.spend(matching_work(1, ancestor))) return false;
            if (!must_be_next) last_anywhere = .{ .part = part, .left = left };
            if (matching.is_one(&part.simple, ancestor)) {
                const outer = part.around;
                if (outer.text.len == 0) return true;
                part = outer.last().?;
                must_be_next = outer.parent;
                left -= 1;
            } else {
                const again = last_anywhere orelse return false;
                assert(again.left >= left);
                part = again.part;
                must_be_next = false;
                left = again.left - 1;
            }
        }
        return false;
    }
};

/// The work of matching `rules_count` rules to `element`, counted in rules matched to one
/// with as many bytes of classes and id as most have: each rule may read all of them.
pub fn matching_work(rules_count: u32, element: *const Element) u64 {
    const id_bytes = if (element.id) |id| id.len else 0;
    const each = 1 + (@as(u64, element.classes.len) + id_bytes) / names_bytes_usual;
    const work = rules_count * each;
    assert(work >= rules_count);
    return work;
}
/// The bytes of classes and id few elements have more of.
const names_bytes_usual = 64;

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
/// comments, strings and addresses: its end for none.
fn find(text: []const u8, from: u32, wanted: []const u8) u32 {
    assert(text.len <= std.math.maxInt(u32));
    assert(from <= text.len);
    var at = from;
    while (at < text.len) {
        const byte = text[at];
        if (std.mem.indexOfScalar(u8, wanted, byte) != null) return at;
        at = comment_end(text, at) orelse token_end(text, at);
        assert(at <= text.len);
    }
    return @intCast(text.len);
}

/// Past the string or the address that opens at `at`, or else the byte there.
fn token_end(text: []const u8, at: u32) u32 {
    assert(at < text.len);
    return switch (text[at]) {
        '"', '\'' => string_end(text, at),
        'u', 'U' => address_end(text, at) orelse at + 1,
        else => at + 1,
    };
}

/// Past the unquoted `url()` that opens at `at`: null for none there, or one that holds what
/// only a string may.
fn address_end(text: []const u8, at: u32) ?u32 {
    // CSS 2.1, 4.1.1, 4.3.4
    assert(at < text.len);
    const opening = "url(";
    if (!std.ascii.startsWithIgnoreCase(text[at..], opening)) return null;
    if (at > 0 and name_byte(text[at - 1])) return null;
    const start = past_whitespace(text, @intCast(at + opening.len));
    var end = start;
    while (end < text.len) : (end += 1) switch (text[end]) {
        '\\' => end += 1,
        ')' => return end + 1,
        '"', '\'', '(' => return null,
        else => |byte| if (std.mem.indexOfScalar(u8, whitespace, byte) != null) {
            const close = past_whitespace(text, end);
            const closes = close < text.len and text[close] == ')';
            return if (closes) close + 1 else null;
        },
    };
    return null;
}

/// Where the white space from `from` on ends.
fn past_whitespace(text: []const u8, from: u32) u32 {
    assert(from <= text.len);
    const past = std.mem.indexOfNonePos(u8, text, from, whitespace) orelse text.len;
    assert(past >= from);
    return @intCast(past);
}

/// Past the comment that opens at `at`, to the text's end if it never closes: null for
/// none there.
fn comment_end(text: []const u8, at: u32) ?u32 {
    assert(at < text.len);
    if (!std.mem.startsWith(u8, text[at..], "/*")) return null;
    const end = std.mem.indexOfPos(u8, text, at + 2, "*/") orelse return @intCast(text.len);
    assert(end >= at + 2);
    return @intCast(end + 2);
}

/// Past the string that opens at `at`; one never closed ends with its line (4.2).
fn string_end(text: []const u8, at: u32) u32 {
    const quote = text[at];
    assert(at < text.len);
    assert(quote == '"' or quote == '\'');
    var end = at + 1;
    while (end < text.len) : (end += 1) {
        if (text[end] == '\\') {
            end += 1;
        } else if (text[end] == quote or text[end] == '\n') {
            return end + 1;
        }
    }
    return @intCast(text.len);
}

/// `text` without the white space and comments round it: null with a comment inside.
fn bare(text: []const u8) ?[]const u8 {
    const start = skip_space_and_comments(text, 0);
    var end = start;
    while (end < text.len) {
        if (comment_end(text, end) != null) break;
        end = token_end(text, end);
    }
    assert(end >= start);
    if (skip_space_and_comments(text, end) < text.len) return null;
    return std.mem.trim(u8, text[start..end], whitespace);
}

/// Past white space and CSS comments (`/* */`).
fn skip_space_and_comments(text: []const u8, from: u32) u32 {
    var at = from;
    while (at < text.len) {
        at = past_whitespace(text, at);
        if (at == text.len) break;
        at = comment_end(text, at) orelse break;
    }
    assert(at >= from);
    assert(at <= text.len);
    return at;
}

/// Where the block of the `@media` at `at` opens, when it's one for screens (7.2.1): null
/// for any other at-rule, or one with no block.
fn media_open(text: []const u8, at: u32) ?u32 {
    assert(text[at] == '@');
    const keyword = "@media";
    if (!std.ascii.startsWithIgnoreCase(text[at..], keyword)) return null;
    const from = at + @as(u32, keyword.len);
    const end = find(text, from, ";{");
    if (end == text.len or text[end] == ';') return null;
    if (from < end and name_byte(text[from])) return null;
    assert(end >= from);
    return if (lists_screens(text[from..end])) end else null;
}

/// Past an at-rule (CSS 2.1, 4.1.5): to its `;`, or past its block.
fn at_rule_end(text: []const u8, at: u32) u32 {
    assert(at < text.len);
    assert(text[at] == '@');
    const end = find(text, at, ";{");
    if (end == text.len) return end;
    return if (text[end] == '{') block_of(text, end).end else end + 1;
}

/// Where what's in a block ends, and the block: both the text's end where it never closes.
const Block = struct { inside_end: u32, end: u32 };

/// The block that opens at `open`, its nested blocks within it.
fn block_of(text: []const u8, open: u32) Block {
    assert(open < text.len);
    assert(text[open] == '{');
    var depth: u32 = 0;
    var at = open;
    while (at < text.len) : (at += 1) {
        at = find(text, at, "{}");
        if (at == text.len) break;
        if (text[at] == '{') depth += 1 else depth -= 1;
        if (depth == 0) return .{ .inside_end = at, .end = at + 1 };
    }
    assert(depth > 0);
    const end: u32 = @intCast(text.len);
    return .{ .inside_end = end, .end = end };
}

test "a sheet's rules are read past comments and at-rules, to a block never closed" {
    var groups: Groups = .of("/* made */ @import url(a.css); " ++
        "@media print { .x { color: red } } h1, .a.b, g > p, p:hover { margin: 0 } " ++
        "#c { color: red");
    const first = groups.next().?;
    var selectors = first.each();
    try std.testing.expectEqualStrings("h1", selectors.next().?.subject.name.?);
    try std.testing.expectEqual(@as(u32, 2), selectors.next().?.subject.class_count);
    try std.testing.expect(selectors.next().?.around.parent);
    try std.testing.expect(selectors.next() == null);
    try std.testing.expectEqualStrings(" margin: 0 ", first.declarations);
    const last = groups.next().?;
    try std.testing.expectEqualStrings(" color: red", last.declarations);
    try std.testing.expect(groups.next() == null);
}

test "rules apply from the least specific, the later of two alike last" {
    var groups: Groups = .of("#a{} .b{} p{} .c{} *{} .d{}");
    var selectors: [6]Selector = undefined;
    for (&selectors) |*selector| {
        const group = groups.next().?;
        var each = group.each();
        selector.* = each.next().?;
    }
    var order: [6]u32 = undefined;
    sort(&selectors, &order);
    const element: Element = .of("p", " id='a' class='c b'");
    var matching: Matching = .{
        .selectors = &selectors,
        .order = &order,
        .element = &element,
        .ancestors = &.{},
        .work_left = 0,
    };
    for ([_]u32{ 4, 2, 1, 3, 0 }) |place| try std.testing.expectEqual(place, matching.next().?);
    try std.testing.expect(matching.next() == null);
}

test "declarations are read with their importance, one without a colon passed over" {
    var declarations: Declarations = .{ .text = "color; a : b !important ;; c:;d:e" };
    const want = [_]Declaration{
        .{ .name = "a", .value = "b", .important = true }, .{ .name = "c", .value = "" },
        .{ .name = "d", .value = "e" },
    };
    for (want) |expected| {
        const read = declarations.next().?;
        try std.testing.expectEqualStrings(expected.name, read.name);
        try std.testing.expectEqualStrings(expected.value, read.value);
        try std.testing.expectEqual(expected.important, read.important);
    }
    try std.testing.expect(declarations.next() == null);
}

test "a declaration's importance may stand apart from its `!`, in any case; another word drops it" {
    // CSS 2.1, 4.1.1
    var declarations: Declarations = .{ .text = "a: b ! important; c: d !/* */IMPORTANT ;" ++
        "e: f/**/!important; g: h !ie; i: j !; q: '!important'" };
    const want = [_]Declaration{
        .{ .name = "a", .value = "b", .important = true },
        .{ .name = "c", .value = "d", .important = true },
        .{ .name = "e", .value = "f", .important = true },
        .{ .name = "q", .value = "'!important'" },
    };
    for (want) |expected| {
        const read = declarations.next().?;
        try std.testing.expectEqualStrings(expected.name, read.name);
        try std.testing.expectEqualStrings(expected.value, read.value);
        try std.testing.expectEqual(expected.important, read.important);
    }
    try std.testing.expect(declarations.next() == null);
}

test "an address in `url()` is one token, whatever it holds; a quoted one is a string's" {
    // CSS 2.1, 4.3.4
    var groups: Groups = .of("a{fill:url(#g!1); b: URL( data:x;y,{}/*z ) !important; " ++
        "c: url( ');!}' ); d: url(\\);!); e: url(x y); f: curl(!); g: url(never;} h{i:j}");
    const group = groups.next().?;
    var declarations: Declarations = .{ .text = group.declarations };
    const want = [_]Declaration{
        .{ .name = "fill", .value = "url(#g!1)" },
        .{ .name = "b", .value = "URL( data:x;y,{}/*z )", .important = true },
        .{ .name = "c", .value = "url( ');!}' )" },
        .{ .name = "d", .value = "url(\\);!)" },
        .{ .name = "e", .value = "url(x y)" },
        .{ .name = "g", .value = "url(never" },
    };
    for (want) |expected| {
        const read = declarations.next().?;
        try std.testing.expectEqualStrings(expected.name, read.name);
        try std.testing.expectEqualStrings(expected.value, read.value);
        try std.testing.expectEqual(expected.important, read.important);
    }
    try std.testing.expect(declarations.next() == null);
    var selectors = groups.next().?.each();
    try std.testing.expectEqualStrings("h", selectors.next().?.subject.name.?);
}

test "comments and strings may stand anywhere; what a comment is inside of is passed over" {
    var groups: Groups = .of("\u{feff}@charset \"a;{\"; .a /* , .x */, .b/* */ .c, " ++
        "/**/ .d" ++
        "{ /* one */ color: red /* } */; /* display: none; */ q: \"};\\\"/*\"; " ++
        "m: 1 /* two */ 2; n/**/: 'x } .e { r: s /* never closed");
    const first = groups.next().?;
    var selectors = first.each();
    try std.testing.expectEqualStrings("a", selectors.next().?.subject.classes[0]);
    const past = selectors.next().?;
    try std.testing.expectEqualStrings("d", past.subject.classes[0]);
    try std.testing.expect(selectors.next() == null);
    var declarations: Declarations = .{ .text = first.declarations };
    const color = declarations.next().?;
    try std.testing.expectEqualStrings("color", color.name);
    try std.testing.expectEqualStrings("red", color.value);
    const quoted = declarations.next().?;
    try std.testing.expectEqualStrings("\"};\\\"/*\"", quoted.value);
    try std.testing.expectEqualStrings("n", declarations.next().?.name);
    try std.testing.expect(declarations.next() == null);
    try std.testing.expect(groups.next() == null);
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

test "an element is matched by what it's in, near or far, while work is left" {
    const ancestors = [_]Element{
        .of("body", ""),            .of("div", " class='a' id='one'"),
        .of("div", " class='b'"),   .of("section", " class='a'"),
        .of("div", " class='b c'"), .of("p", ""),
    };
    const element: Element = .of("i", " class='x'");
    const cases = [_]struct { []const u8, bool }{
        .{ "p i", true },                  .{ "p > i", true },
        .{ "div i", true },                .{ "div > i", false },
        .{ "body #one p>.x", true },       .{ "#one > .b i", true },
        .{ "section > .b > p > i", true }, .{ "#one > section i", false },
        .{ ".c .b i", false },             .{ ".a .a i.x", true },
        .{ "html i", false },              .{ "* > * i", true },
    };
    for (cases) |case| {
        const selectors = [_]Selector{Selector.of(case[0]).?};
        var matching: Matching = .{
            .selectors = &selectors,
            .order = &.{0},
            .element = &element,
            .ancestors = &ancestors,
            .work_left = 100,
        };
        try std.testing.expectEqual(case[1], matching.next() != null);
        matching.at = 0;
        matching.work_left = 0;
        try std.testing.expect(matching.next() == null);
    }
}

test "a selector of parts is as specific as them together, and none with a part not read" {
    const selector = Selector.of("#a .b.c > p").?;
    const wanted = specificity_id + 2 * specificity_class + specificity_type;
    try std.testing.expectEqual(@as(u32, wanted), selector.specificity);
    var parts_read = selector.parts();
    try std.testing.expectEqualStrings("p", parts_read.next().?.name.?);
    try std.testing.expectEqual(@as(u32, 2), parts_read.next().?.class_count);
    try std.testing.expectEqualStrings("a", parts_read.next().?.id.?);
    try std.testing.expect(parts_read.next() == null);
    const unread = [_][]const u8{
        "> p", "a + p", "a ~ p", "a:hover p", "a >> p", "a > ", "[b~=c]", "#a#b",
    };
    for (unread) |text| try std.testing.expect(Selector.of(text) == null);
    const parts: [selector_parts_max + 1][2]u8 = @splat("a ".*);
    const many = std.mem.sliceAsBytes(&parts);
    try std.testing.expect(Selector.of(many[2 .. many.len - 1]) != null);
    try std.testing.expect(Selector.of(many[0 .. many.len - 1]) == null);
}

test "a @media inside more than are read is passed over" {
    const alloc = std.testing.allocator;
    const media = "@media all{";
    const opened: [media_depth_max][media.len]u8 = @splat(media.*);
    const text = try std.mem.concat(alloc, u8, &.{
        std.mem.sliceAsBytes(&opened), "a{}", media, " c{} } b{}",
    });
    defer alloc.free(text);
    var groups: Groups = .of(text);
    try std.testing.expectEqualStrings("a", groups.next().?.selectors);
    try std.testing.expectEqualStrings("b", groups.next().?.selectors);
}

test "a @media for screens has its rules read, another passed over" {
    var groups: Groups = .of("@media print{a{}} @MEDIA screen, print { b{} " ++
        "@media all{c{}} } @media screen and (color){d{}} @mediator{e{}} " ++
        "@media screen{ @import 'x' } } f{} @media screen{ g{}");
    for ([_][]const u8{ "b", "c", "} f", "g" }) |name| {
        const group = groups.next().?;
        try std.testing.expectEqualStrings(name, std.mem.trim(u8, group.selectors, whitespace));
    }
    try std.testing.expect(groups.next() == null);
}

test "an attribute is asked for by its name, and its value where one is written" {
    const attributes = " epub:type='note' data-type='part one' hidden class='x'";
    const element: Element = .of("div", attributes);
    const cases = [_]struct { []const u8, ?bool }{
        .{ "[hidden]", true },                       .{ "div.x[data-type=\"part one\"]", true },
        .{ "[data-type = 'part one'].x", true },     .{ "[data-type=part]", false },
        .{ "[data-type]", true },                    .{ "[type]", false },
        .{ "section[data-type='part one']", false }, .{ "[hidden][data-type]", true },
        .{ "[data-type^='part']", null },            .{ "[data-type='a]']", null },
        .{ "[]", null },                             .{ "x]", null },
        .{ "[data-type='part one']", true },         .{ "[data-type=\"part one']", null },
        .{ "[hidden].x[data-type=part]", false },    .{ "[hidden][lang]", false },
    };
    for (cases) |case| {
        const selector = Selector.of(case[0]) orelse {
            try std.testing.expect(case[1] == null);
            continue;
        };
        var matching: Matching = .{
            .selectors = &.{selector},
            .order = &.{0},
            .element = &element,
            .ancestors = &.{},
            .work_left = 9,
        };
        try std.testing.expectEqual(case[1].?, matching.next() != null);
    }
    const both = Selector.of("div[hidden][data-type]").?;
    const wanted = 2 * specificity_class + specificity_type;
    try std.testing.expectEqual(@as(u32, wanted), both.specificity);
    const attribute = "[a]";
    const most: [selector_attributes_max + 1][attribute.len]u8 = @splat(attribute.*);
    const many = std.mem.sliceAsBytes(&most);
    try std.testing.expect(Selector.of(many[attribute.len..]) != null);
    try std.testing.expect(Selector.of(many) == null);
    const inside = Selector.of("[data-type='a > b'] p").?;
    try std.testing.expectEqualStrings("[data-type='a > b']", inside.around.text);
}
