//! An SVG document read into the elements noface draws (SVG 1.1 Second Edition): a
//! tree of them, each its kind, its name, its attributes as written and where it sits,
//! with the runs of characters of its text, its ids found once (5.10.1), and its
//! `<style>` elements' rules (6.4), after those of the chapter it's written into. An
//! element noface doesn't draw, and everything inside it, isn't kept: scripting (18),
//! animation (19), filters (15), masks (14.4), markers (11.6), `foreignObject` (23.3),
//! fonts (20) and the document's metadata, so none of them is drawn. The tree is bounded: past
//! `elements_max` elements, or `depth_max` deep, an element isn't kept, so a damaged
//! file's markup takes no more than that, read once through.
const std = @import("std");
const assert = std.debug.assert;
const css = @import("../text/css.zig");
const xml = @import("../base/xml.zig");
const numbers = @import("../gfx/svg_numbers.zig");
const svg_style = @import("svg_style.zig");
const Budget = @import("../gfx/work_budget.zig").Budget;

/// The most elements a document keeps, its runs of characters among them: a map's
/// thousands of shapes, and far past any book's picture. Past it, the rest isn't drawn.
pub const elements_max = 1 << 16;
/// The deepest an element is kept, the document's root at one: deeper ones aren't.
pub const depth_max = 64;
/// The most elements one's `href`s lead through for what it doesn't say (13.2.2, 13.3),
/// itself the first: past them, what's left unsaid is the initial value. A loop of them
/// ends there too.
pub const chain_max = 8;
/// The work visiting an element takes; looking past one of its attributes each time
/// another is looked for, and past or through a byte of them.
const visit_work = 2_000;
const attribute_work = 4_500;
const attribute_byte_work = 180;
/// No node: an element without a parent, a child or a sibling after it.
pub const none = std.math.maxInt(u32);

comptime {
    assert(elements_max < none);
    assert(depth_max <= elements_max);
}

/// The elements drawn or read for drawing, and the runs of characters a text holds.
pub const Kind = enum {
    svg,
    g,
    a,
    @"switch",
    symbol,
    defs,
    use,
    path,
    rect,
    circle,
    ellipse,
    line,
    polyline,
    polygon,
    text,
    tspan,
    image,
    clip_path,
    linear_gradient,
    radial_gradient,
    stop,
    pattern,
    /// A run of a text's characters, its raw text as `attributes`.
    chars,
};

/// The elements by their names (SVG 1.1's element index, appendix L).
const kinds = [_]struct { []const u8, Kind }{
    .{ "svg", .svg },                        .{ "g", .g },
    .{ "a", .a },                            .{ "switch", .@"switch" },
    .{ "symbol", .symbol },                  .{ "defs", .defs },
    .{ "use", .use },                        .{ "path", .path },
    .{ "rect", .rect },                      .{ "circle", .circle },
    .{ "ellipse", .ellipse },                .{ "line", .line },
    .{ "polyline", .polyline },              .{ "polygon", .polygon },
    .{ "text", .text },                      .{ "tspan", .tspan },
    .{ "image", .image },                    .{ "clipPath", .clip_path },
    .{ "linearGradient", .linear_gradient }, .{ "radialGradient", .radial_gradient },
    .{ "stop", .stop },                      .{ "pattern", .pattern },
};

comptime {
    assert(kinds.len + 1 == std.enums.values(Kind).len); // Every element's, but a run's
}

pub const Node = struct {
    kind: Kind,
    /// Its element's name, its namespace's prefix left off: what a selector matches.
    name: []const u8,
    /// Its attributes as written, read by `xml.attribute`; a run's raw text.
    attributes: []const u8,
    id: ?[]const u8 = null, // As its attributes say, found once
    classes: []const u8 = "",
    parent: u32,
    first_child: u32 = none,
    last_child: u32 = none,
    next_sibling: u32 = none,

    /// The element as the style sheet's selectors see it.
    pub fn element(node: *const Node) css.Element {
        assert(node.kind != .chars);
        return .{
            .name = node.name,
            .attributes = node.attributes,
            .id = node.id,
            .classes = node.classes,
        };
    }

    pub fn attribute(node: *const Node, name: []const u8) ?[]const u8 {
        assert(node.kind != .chars);
        return xml.attribute(node.attributes, name);
    }
};

pub const Document = struct {
    /// The root, an `svg`, first.
    nodes: []const Node,
    sheet: *const svg_style.Sheet,
    ids: std.StringHashMapUnmanaged(u32),

    /// The element whose `id` is `id`: the first one with it.
    pub fn by_id(doc: *const Document, id: []const u8) ?u32 {
        const index = doc.ids.get(id) orelse return null;
        assert(index < doc.nodes.len);
        assert(doc.nodes[index].kind != .chars);
        return index;
    }

    /// The element an `href` names in the document (`#id`, 5.3.2): null for one that
    /// names nothing here, or another file.
    pub fn by_href(doc: *const Document, node: *const Node) ?u32 {
        const href = node.attribute("href") orelse return null;
        if (href.len < 2 or href[0] != '#') return null;
        return doc.by_id(href[1..]);
    }

    /// The style of element `index`, whose parent is styled `parent`, its lengths'
    /// percentages of `viewport`: the reading of the rules that match it charged to
    /// `budget`, but not `element_work`, which whoever visits it pays.
    pub fn style_of(
        doc: *const Document,
        index: u32,
        parent: *const svg_style.Style,
        viewport: svg_style.Viewport,
        budget: *Budget,
    ) svg_style.Style {
        assert(index < doc.nodes.len);
        var room: [depth_max]css.Element = undefined;
        const ancestors = if (doc.sheet.nested) doc.ancestors_of(index, &room) else &.{};
        const element = doc.nodes[index].element();
        const declared: svg_style.Declared = .of(element, ancestors, doc.sheet, budget);
        const style = svg_style.computed(parent, &declared, viewport);
        assert(style.font_size >= 0);
        return style;
    }

    /// The elements `index` is in, the outermost first, in `room`: those of the document,
    /// not of a chapter it's written into.
    fn ancestors_of(
        doc: *const Document,
        index: u32,
        room: *[depth_max]css.Element,
    ) []const css.Element {
        assert(index < doc.nodes.len);
        var start: u32 = depth_max;
        var at = doc.nodes[index].parent;
        // Bounded: none is kept deeper than `depth_max`
        while (at != none) {
            start -= 1;
            room[start] = doc.nodes[at].element();
            at = doc.nodes[at].parent;
        }
        assert(start <= depth_max);
        return room[start..];
    }

    /// The first value of `name` along the chain of `href`s from paint server `node`,
    /// each taking what it doesn't say from the next (13.2.2, 13.2.3, 13.3).
    pub fn chain_attribute(doc: *const Document, node: u32, name: []const u8) ?[]const u8 {
        assert(node < doc.nodes.len);
        assert(name.len > 0);
        var at = node;
        for (0..chain_max) |_| {
            const element_at = &doc.nodes[at];
            if (element_at.attribute(name)) |value| return value;
            at = doc.by_href(element_at) orelse return null;
        }
        return null;
    }

    /// The length paint server `node` says for `name`, or takes along its chain: null for
    /// none, or one that isn't a length.
    pub fn chain_length(doc: *const Document, node: u32, name: []const u8) ?numbers.Length {
        return numbers.length_of(doc.chain_attribute(node, name) orelse return null);
    }

    /// Whether paint server `node`'s numbers are in its element's box, by `units`, its
    /// `gradientUnits` or `patternUnits` (13.2.2, 13.3: `objectBoundingBox`, the default),
    /// rather than user space.
    pub fn chain_in_box(doc: *const Document, node: u32, units: []const u8) bool {
        const said = doc.chain_attribute(node, units) orelse return true;
        return !std.mem.eql(u8, said, "userSpaceOnUse");
    }

    /// The work an element's drawing takes before anything of it is painted: its
    /// attributes read, and the style sheet's rules matched against it.
    pub fn element_work(doc: *const Document, index: u32) u64 {
        assert(index < doc.nodes.len);
        assert(doc.nodes[index].kind != .chars); // A run of text, whose bytes aren't attributes
        const text = doc.nodes[index].attributes;
        var attributes: xml.Attributes = .{ .text = text };
        var read = @as(u64, text.len) * attribute_byte_work;
        while (attributes.next()) |_| read += attribute_work; // An attribute a turn
        const matching = css.matching_work(doc.sheet.count, &doc.nodes[index].element());
        return visit_work + read + matching * svg_style.rule_work;
    }
};

/// What reading a document holds as it goes: the elements open, and an element not kept
/// that's open, with how deep inside it the markup is.
const Reading = struct {
    nodes: std.ArrayList(Node),
    open: [depth_max]u32 = undefined,
    open_count: u32 = 0,
    /// The depth of tags open inside an element passed over; none while none is.
    passing: u32 = 0,
    /// Inside a `<style>` element: its text is its rules.
    in_style: bool = false,
    styles: std.ArrayList([]const u8) = .empty, // Its own sheets' texts
    names: svg_style.Names = .{},

    /// Whether what's read next is a text's: straight in it, or in the `tspan`s and links
    /// (17.1) of one. A link round shapes has no text of its own.
    fn in_text(reading: *const Reading) bool {
        assert(reading.open_count > 0);
        assert(reading.open_count <= depth_max);
        var depth = reading.open_count;
        while (depth > 0) {
            depth -= 1;
            const kind = reading.nodes.items[reading.open[depth]].kind;
            if (kind == .text) return true;
            if (kind != .tspan and kind != .a) return false;
        }
        return false;
    }
};

/// The document in `data`, read into `work`: null when it isn't an SVG (its first
/// element isn't `svg`). `styles` are the style sheets of the chapter it's written into,
/// their rules before the document's own; none for one that's a file of its own. Reading
/// the rules is charged to `budget`, as a chapter's are read again for each SVG in it.
pub fn parse(
    work: std.mem.Allocator,
    data: []const u8,
    styles: []const []const u8,
    budget: *Budget,
) error{OutOfMemory}!?Document {
    const sheet = try work.create(svg_style.Sheet);
    sheet.* = .{};
    var reading: Reading = .{ .nodes = .empty };
    // Each node a tag or the text after one at most: made once, never outgrown
    const tags = std.mem.count(u8, data, "<");
    try reading.nodes.ensureTotalCapacity(work, @min(elements_max, 2 * tags + 1));
    var ids: std.StringHashMapUnmanaged(u32) = .empty;
    var t: xml.Tokenizer = .{ .data = data };
    // Bounded: each token moves on through the data
    while (t.next()) |token| switch (token) {
        .open => |tag| {
            if (reading.nodes.items.len == 0 and !std.mem.eql(u8, tag.name, "svg")) return null;
            try opened(work, &reading, &ids, &tag);
        },
        .close => |name| closed(&reading, name),
        .text => |text| try text_read(work, &reading, text),
    };
    if (reading.nodes.items.len == 0) return null;
    // Its elements all known, the rules that may be for one of them
    sheet.source_begun();
    for (styles) |text| sheet.add(text, &reading.names, budget);
    sheet.source_begun();
    for (reading.styles.items) |text| sheet.add(text, &reading.names, budget);
    sheet.settle();
    const doc: Document = .{ .nodes = reading.nodes.items, .sheet = sheet, .ids = ids };
    assert(doc.nodes[0].kind == .svg);
    assert(doc.nodes.len <= elements_max);
    return doc;
}

/// An element's opening tag: kept when it's one noface draws and there's room, else
/// passed over with all inside it.
fn opened(
    work: std.mem.Allocator,
    reading: *Reading,
    ids: *std.StringHashMapUnmanaged(u32),
    tag: *const xml.Tag,
) error{OutOfMemory}!void {
    assert(reading.open_count <= depth_max);
    if (reading.passing > 0 or reading.in_style) {
        if (!tag.self_closing) reading.passing += 1;
        return;
    }
    if (std.mem.eql(u8, tag.name, "style")) {
        if (tag.self_closing) return;
        if (css.for_screens(tag.attributes)) reading.in_style = true else reading.passing = 1;
        return;
    }
    const kind = kind_of(tag.name);
    const full = reading.nodes.items.len == elements_max or reading.open_count == depth_max;
    if (kind == null or full) {
        if (!tag.self_closing) reading.passing = 1;
        return;
    }
    const element: css.Element = .of(tag.name, tag.attributes);
    try reading.names.add(work, &element);
    const index = try add(work, reading, .{
        .kind = kind.?,
        .name = element.name,
        .attributes = element.attributes,
        .id = element.id,
        .classes = element.classes,
        .parent = undefined,
    });
    if (element.id) |id| {
        const slot = try ids.getOrPut(work, id);
        if (!slot.found_existing) slot.value_ptr.* = index;
    }
    if (!tag.self_closing) {
        reading.open[reading.open_count] = index;
        reading.open_count += 1;
    }
    assert(reading.open_count <= depth_max);
}

/// A closing tag: the element passed over inside ends, else the style, else the open
/// element of that name and those left open inside it, as a forgiving reader takes a
/// file whose tags don't nest; one closing nothing open is passed over.
fn closed(reading: *Reading, name: []const u8) void {
    assert(reading.open_count <= depth_max);
    if (reading.passing > 0) {
        reading.passing -= 1;
        return;
    }
    if (reading.in_style) {
        reading.in_style = false;
        return;
    }
    const nodes = reading.nodes.items;
    var depth = reading.open_count;
    for (0..reading.open_count) |_| {
        depth -= 1;
        if (std.mem.eql(u8, nodes[reading.open[depth]].name, name)) break;
    } else return; // None open of that name
    reading.open_count = depth;
    assert(reading.open_count < depth_max);
}

/// Text: a style sheet's, or a text's characters, or nothing.
fn text_read(
    work: std.mem.Allocator,
    reading: *Reading,
    text: []const u8,
) error{OutOfMemory}!void {
    if (reading.passing > 0) return;
    if (reading.in_style) return reading.styles.append(work, text);
    if (reading.open_count == 0) return;
    if (!reading.in_text()) return;
    if (reading.nodes.items.len == elements_max) return;
    const run: Node = .{ .kind = .chars, .name = "", .attributes = text, .parent = undefined };
    _ = try add(work, reading, run);
}

/// `node` kept as the last child of the element open, or as the root.
fn add(work: std.mem.Allocator, reading: *Reading, node: Node) error{OutOfMemory}!u32 {
    assert(reading.nodes.items.len < elements_max);
    const index: u32 = @intCast(reading.nodes.items.len);
    const parent = if (reading.open_count > 0) reading.open[reading.open_count - 1] else none;
    var kept = node;
    kept.parent = parent;
    try reading.nodes.append(work, kept);
    if (parent != none) {
        const nodes = reading.nodes.items;
        const last = nodes[parent].last_child;
        if (last == none) nodes[parent].first_child = index else nodes[last].next_sibling = index;
        nodes[parent].last_child = index;
    }
    assert(reading.nodes.items.len == index + 1);
    return index;
}

fn kind_of(name: []const u8) ?Kind {
    for (kinds) |known| {
        if (std.mem.eql(u8, known[0], name)) return known[1];
    }
    return null;
}

test "a document is read into the elements drawn, those that aren't left out with theirs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const svg =
        \\<?xml version="1.0"?><svg xmlns="http://www.w3.org/2000/svg">
        \\<style><![CDATA[ .a { fill: red } .none { fill: red } ]]></style>
        \\<filter id="f"><feGaussianBlur id="blur"/></filter>
        \\<g id="g1"><rect id="r" class="a"/><text>Hello <tspan>there</tspan></text></g>
        \\<path></svg>
    ;
    var budget: Budget = .unlimited;
    const doc = (try parse(arena.allocator(), svg, &.{"g { fill: blue }"}, &budget)).?;
    try std.testing.expectEqual(@as(u32, 2), doc.sheet.count); // Those for one of them
    try std.testing.expect(doc.by_id("blur") == null); // Inside a filter: not kept
    try std.testing.expect(doc.by_id("f") == null);
    const g = doc.by_id("g1").?;
    try std.testing.expectEqual(Kind.g, doc.nodes[g].kind);
    try std.testing.expectEqual(@as(u32, 0), doc.nodes[g].parent);
    const rect = doc.nodes[g].first_child;
    try std.testing.expectEqual(doc.by_id("r").?, rect);
    const text = doc.nodes[rect].next_sibling;
    const chars = doc.nodes[text].first_child;
    try std.testing.expectEqualStrings("Hello ", doc.nodes[chars].attributes);
    const tspan = doc.nodes[chars].next_sibling;
    try std.testing.expectEqual(Kind.tspan, doc.nodes[tspan].kind);
    // The path left open closes with the root, and is its last child
    try std.testing.expectEqual(Kind.path, doc.nodes[doc.nodes[0].last_child].kind);
    const page = "<html><svg/></html>";
    try std.testing.expect(try parse(arena.allocator(), page, &.{}, &budget) == null);
}

test "an element is styled by what it's in, in the document" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const svg = "<svg><g class='k'><g><rect id='in'/></g><rect id='child'/></g>" ++
        "<rect id='out'/></svg>";
    var budget: Budget = .unlimited;
    const sheet = ".k rect { font-size: 20px } .k > rect { font-size: 30px }";
    const doc = (try parse(arena.allocator(), svg, &.{sheet}, &budget)).?;
    const viewport: svg_style.Viewport = .{ .width = 10, .height = 10 };
    const cases = [_]struct { []const u8, f32 }{
        .{ "in", 20 }, .{ "child", 30 }, .{ "out", numbers.font_size_default },
    };
    for (cases) |case| {
        const style = doc.style_of(doc.by_id(case[0]).?, &.{}, viewport, &budget);
        try std.testing.expectEqual(case[1], style.font_size);
    }
}

test "a sheet of its own for print isn't read, one for screens is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const svg = "<svg><style media='print'>rect{fill:red} g{fill:red}</style>" ++
        "<style media='print, screen'>rect{fill:blue}</style><rect id='r'/></svg>";
    var budget: Budget = .unlimited;
    const doc = (try parse(arena.allocator(), svg, &.{}, &budget)).?;
    try std.testing.expectEqual(@as(u32, 1), doc.sheet.count);
    try std.testing.expect(doc.by_id("r") != null); // Read on past the sheet left out
}

test "elements past the depth kept aren't, nor what's inside them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var markup: std.ArrayList(u8) = .empty;
    const alloc = arena.allocator();
    try markup.appendSlice(alloc, "<svg>");
    for (0..depth_max + 10) |_| try markup.appendSlice(alloc, "<g>");
    try markup.appendSlice(alloc, "<rect id='deep'/>");
    for (0..depth_max + 10) |_| try markup.appendSlice(alloc, "</g>");
    try markup.appendSlice(alloc, "<rect id='after'/></svg>");
    var budget: Budget = .unlimited;
    const doc = (try parse(alloc, markup.items, &.{}, &budget)).?;
    // The root and the groups inside it to the depth kept, and the rectangle after them
    try std.testing.expectEqual(@as(usize, depth_max + 1), doc.nodes.len);
    try std.testing.expect(doc.by_id("deep") == null);
    const after = doc.by_id("after").?;
    try std.testing.expectEqual(@as(u32, 0), doc.nodes[after].parent); // Back at the root
}
