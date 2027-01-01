//! An SVG's elements in the order they're drawn (SVG 1.1 Second Edition), a step at a time,
//! for what draws them (svg.zig) and what finds the words in them (svg_words.zig): each with
//! its style, its transform (7) and its viewport, those of others entered by a frame each and
//! ended. Bounded by `frames_max`, `uses_max` and `budget`.
const std = @import("std");
const assert = std.debug.assert;
const rows = @import("../gfx/rows.zig");
const Budget = @import("../gfx/work_budget.zig").Budget;
const svg_header = @import("../gfx/svg_header.zig");
const numbers = @import("../gfx/svg_numbers.zig");
const matrix = @import("../pdf/matrix.zig");
const page_work = @import("page_work.zig");
const svg_path = @import("svg_path.zig");
const svg_pattern = @import("svg_pattern.zig");
const svg_style = @import("svg_style.zig");
const svg_tree = @import("svg_tree.zig");
const Box = matrix.Box;
const Matrix = matrix.Matrix;
const Node = svg_tree.Node;
const Style = svg_style.Style;
const Viewport = svg_style.Viewport;

/// The most `use`s gone through inside each other (5.6): past them, one is nothing, so a
/// `use` naming itself or an element around it ends.
const uses_max = 4;
/// The most elements gone through inside each other: the tree's depth, again for each `use`, and
/// all of that again for each pattern's cell, whose `use`s are counted from its own first.
pub const frames_max = svg_tree.depth_max * (uses_max + 1) * (svg_pattern.cells_max + 1);

/// The most elements passed over looking for a step: each spends some of a page's work.
const steps_max = page_work.page_work_max + 1;

comptime {
    assert(frames_max >= svg_tree.depth_max);
}

/// An element entered, whose children come next.
const Frame = struct {
    element: u32,
    next: u32,
    /// Whether `next` is the one that's drawn: a `use`'s element, or a `switch`'s first.
    only: bool = false,
    /// What its children are placed from.
    placed: Placed,
    /// From its children's space to its own: its own viewport's placing, when it has one.
    inside: Matrix = .{},
    /// How many `use`s it's inside.
    uses: u32,
};

/// Where an element is: its style, its transform to the picture's pixels, and the
/// viewport its lengths are of.
pub const Placed = struct { style: Style, ctm: Matrix, viewport: Viewport };

/// An element entered, its children next: where it is, and its own viewport's bounds when
/// it has one, through `ctm`, which what's in it is clipped to (14.3.3).
pub const Entered = struct {
    placed: Placed,
    clipped: ?Bounds = null,

    pub const Bounds = struct { box: Box, ctm: Matrix };
};

pub const Leaf = struct { element: u32, placed: Placed };

/// What comes next: an element entered, a shape, a text or an image, or the innermost
/// element entered ending.
pub const Step = union(enum) { entered: Entered, leaf: Leaf, ended };

/// A document gone through: `start`, then `next` until it's null. Hundreds of kilobytes of
/// frames, kept in a picture's own memory and off the stack.
pub const Walk = struct {
    doc: *const svg_tree.Document,
    budget: *Budget,
    frames: [frames_max]Frame = undefined,
    /// The elements entered that haven't ended.
    count: u32 = 0,

    /// The root entered, filling `size`: null for one that isn't displayed.
    pub fn start(walk: *Walk, size: rows.Size) ?Entered {
        assert(walk.count == 0);
        const root = &walk.doc.nodes[0];
        assert(root.kind == .svg);
        const view, const fit = root_view(root);
        const width: f32 = @floatFromInt(size.width);
        const height: f32 = @floatFromInt(size.height);
        const ctm = svg_path.placement_matrix(svg_header.placement(view, fit, width, height));
        const viewport: Viewport = .{ .width = view.width, .height = view.height };
        const style = walk.doc.style_of(0, &.{}, viewport, walk.budget);
        if (!style.displayed) return null;
        const placed: Placed = .{ .style = style, .ctm = ctm, .viewport = viewport };
        walk.push(.{ .element = 0, .next = root.first_child, .placed = placed, .uses = 0 });
        return .{ .placed = placed };
    }

    /// What the innermost element `other` has entered holds, gone through from its start and
    /// placed in that element's own space: `next` is null once it has ended.
    pub fn start_inside(walk: *Walk, other: *const Walk) void {
        assert(walk.count == 0);
        assert(other.count > 0);
        assert(walk.doc == other.doc);
        var innermost = other.frames[other.count - 1];
        innermost.placed.ctm = innermost.inside;
        walk.push(innermost);
    }

    /// The next step: null once the root has ended. Past the budget, each element
    /// entered ends in turn.
    pub fn next(walk: *Walk) ?Step {
        assert(walk.count <= frames_max);
        for (0..steps_max) |_| {
            if (walk.count == 0) return null;
            const frame = &walk.frames[walk.count - 1];
            const child = frame.next;
            if (child != svg_tree.none) assert(child < walk.doc.nodes.len);
            const goes_on = child != svg_tree.none and
                walk.budget.spend(walk.doc.element_work(child));
            if (!goes_on) {
                walk.count -= 1;
                return .ended;
            }
            frame.next = if (frame.only) svg_tree.none else walk.doc.nodes[child].next_sibling;
            if (walk.visit(child)) |step| return step;
        }
        unreachable;
    }

    /// Element `child` of the innermost one entered comes again, before those after it.
    pub fn repeat(walk: *Walk, child: u32) void {
        assert(walk.count > 0);
        assert(child < walk.doc.nodes.len);
        walk.frames[walk.count - 1].next = child;
    }

    /// `element` (a pattern, for its cell) entered out of order, styled as where it's written, its
    /// children placed by `ctm` in `viewport`. Whether it was: not past the frames or the budget.
    pub fn enter_apart(walk: *Walk, element: u32, ctm: Matrix, viewport: Viewport) bool {
        assert(element < walk.doc.nodes.len);
        if (walk.count == frames_max) return false;
        const style = walk.style_in_place(element, viewport) orelse return false;
        walk.push(.{
            .element = element,
            .next = walk.doc.nodes[element].first_child,
            .placed = .{ .style = style, .ctm = ctm, .viewport = viewport },
            .uses = 0,
        });
        assert(walk.count > 0);
        return true;
    }

    fn push(walk: *Walk, frame: Frame) void {
        assert(walk.count < frames_max);
        assert(frame.uses <= uses_max);
        walk.frames[walk.count] = frame;
        walk.count += 1;
    }

    /// The step element `child` of the innermost one entered makes: null for one that's
    /// passed over.
    fn visit(walk: *Walk, child: u32) ?Step {
        assert(child < walk.doc.nodes.len);
        assert(walk.count > 0);
        const node = &walk.doc.nodes[child];
        const parent = &walk.frames[walk.count - 1];
        if (!drawn_alone(node.kind, walk.doc.nodes[parent.element].kind)) return null;
        const around = &parent.placed;
        const viewport = around.viewport;
        const placed: Placed = .{
            .style = walk.doc.style_of(child, &around.style, viewport, walk.budget),
            .ctm = own_transform(node).then(around.ctm),
            .viewport = viewport,
        };
        if (!placed.style.displayed) return null;
        const entered = switch (node.kind) {
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon, .text, .image => {
                return .{ .leaf = .{ .element = child, .placed = placed } };
            },
            .g, .a, .@"switch" => walk.enter(child, &placed, parent.uses),
            .svg, .symbol => walk.enter_viewport(child, &placed, parent),
            .use => walk.enter_use(child, &placed, parent.uses),
            .defs, .tspan, .clip_path, .linear_gradient, .radial_gradient => unreachable,
            .stop, .pattern, .chars => unreachable,
        };
        return if (entered) |made| .{ .entered = made } else null;
    }

    /// A group entered: all of its children, or a `switch`'s first, whose test passes as noface
    /// supports no feature or extension one may test for (5.8.2).
    fn enter(walk: *Walk, element: u32, placed: *const Placed, uses: u32) ?Entered {
        if (walk.count == frames_max) return null;
        const node = &walk.doc.nodes[element];
        assert(node.kind == .g or node.kind == .a or node.kind == .@"switch");
        assert(placed.style.displayed);
        walk.push(.{
            .element = element,
            .next = node.first_child,
            .only = node.kind == .@"switch",
            .placed = placed.*,
            .uses = uses,
        });
        return .{ .placed = placed.* };
    }

    /// `use` (5.6): the element it names its one child, moved by its `x` and `y`, its
    /// style inherited from the `use`; none past `uses_max` deep.
    fn enter_use(walk: *Walk, element: u32, placed: *const Placed, uses: u32) ?Entered {
        assert(uses <= uses_max);
        assert(placed.style.displayed);
        if (uses == uses_max) return null;
        if (walk.count == frames_max) return null;
        const node = &walk.doc.nodes[element];
        assert(node.kind == .use);
        const target = walk.doc.by_href(node) orelse return null;
        const x = length_of(node, "x", &placed.style, placed.viewport.width, 0);
        const y = length_of(node, "y", &placed.style, placed.viewport.height, 0);
        var moved = placed.*;
        moved.ctm = (Matrix{ .e = x, .f = y }).then(placed.ctm);
        walk.push(.{
            .element = element,
            .next = target,
            .only = true,
            .placed = moved,
            .uses = uses + 1,
        });
        return .{ .placed = moved };
    }

    /// A nested `svg`, or a `symbol` in the `use` that sizes it (5.1.2, 5.5), entered: a viewport
    /// of its own, all of its parent's by default, its view box placed in it.
    fn enter_viewport(
        walk: *Walk,
        element: u32,
        placed: *const Placed,
        parent: *const Frame,
    ) ?Entered {
        if (walk.count == frames_max) return null;
        const style = &placed.style;
        const node = &walk.doc.nodes[element];
        assert(node.kind == .svg or node.kind == .symbol);
        const around = &walk.doc.nodes[parent.element];
        if (node.kind == .symbol) assert(around.kind == .use);
        const sized = if (node.kind == .symbol) around else node;
        const whole = placed.viewport;
        const x = length_of(node, "x", style, whole.width, 0);
        const y = length_of(node, "y", style, whole.height, 0);
        const width = length_of(sized, "width", style, whole.width, whole.width);
        const height = length_of(sized, "height", style, whole.height, whole.height);
        // SVG 1.1, 5.1.2
        if (!(width > 0) or !(height > 0)) return null;
        const header = svg_header.root_of(node.attributes);
        const moved: Matrix = .{ .e = x, .f = y };
        var inside = moved;
        var viewport: Viewport = .{ .width = width, .height = height };
        if (header.view_box) |box| {
            const fitted = svg_header.placement(box, header.fit, width, height);
            inside = svg_path.placement_matrix(fitted).then(moved);
            viewport = .{ .width = box.width, .height = box.height };
        }
        const uses = parent.uses;
        walk.push(.{
            .element = element,
            .next = node.first_child,
            .placed = .{
                .style = style.*,
                .ctm = inside.then(placed.ctm),
                .viewport = viewport,
            },
            .inside = inside,
            .uses = uses,
        });
        const box: Box = .{ .x0 = 0, .y0 = 0, .x1 = width, .y1 = height };
        assert(box.x0 < box.x1);
        const clipped: Entered.Bounds = .{ .box = box, .ctm = moved.then(placed.ctm) };
        return .{ .placed = placed.*, .clipped = clipped };
    }

    /// The style of `element` where it's written, inherited from each element it's in, their
    /// lengths' percentages of `viewport`: null once reading them spends the budget.
    fn style_in_place(walk: *Walk, element: u32, viewport: Viewport) ?Style {
        const doc = walk.doc;
        const budget = walk.budget;
        assert(element < doc.nodes.len);
        var around: [svg_tree.depth_max]u32 = undefined;
        var count: u32 = 0;
        var at = element;
        for (0..svg_tree.depth_max + 1) |_| {
            if (at == svg_tree.none) break;
            around[count] = at;
            count += 1;
            at = doc.nodes[at].parent;
        } else unreachable;
        assert(count > 0);
        var style: Style = .{};
        for (0..count) |inside| {
            const index = around[count - 1 - inside];
            if (!budget.spend(doc.element_work(index))) return null;
            style = doc.style_of(index, &style, viewport, budget);
        }
        return style;
    }
};

/// What the picture shows of `root`, and how it fits: its view box, or all of its own size
/// stretched to the picture's, which has its shape (svg_header.zig `size`).
fn root_view(root: *const Node) struct { svg_header.ViewBox, svg_header.Fit } {
    assert(root.kind == .svg);
    const header = svg_header.root_of(root.attributes);
    if (header.view_box) |view| return .{ view, header.fit };
    const own = svg_header.size_of(&header);
    const whole: svg_header.ViewBox = .{
        .x = 0,
        .y = 0,
        .width = @floatFromInt(own.width),
        .height = @floatFromInt(own.height),
    };
    return .{ whole, .{ .stretch = true } };
}

/// Whether an element of `kind` is drawn as a child of an element of `parent`: what's
/// only read for drawing others never is, and a `symbol` only by a `use` (5.5).
fn drawn_alone(kind: svg_tree.Kind, parent: svg_tree.Kind) bool {
    return switch (kind) {
        .g, .a, .@"switch", .svg, .use, .text, .image => true,
        .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => true,
        .symbol => parent == .use,
        .defs, .tspan, .clip_path, .linear_gradient, .radial_gradient, .stop => false,
        .pattern, .chars => false,
    };
}

/// An element's own transform (7.6): none where it has none, or one that doesn't read.
pub fn own_transform(node: *const Node) Matrix {
    const said = node.attribute("transform") orelse return .{};
    return svg_path.transform_of(said) orelse .{};
}

/// An element's length `name` in user units, its percentage of `whole`, its `em` of
/// its font's size; `default` where it has none, or one that isn't a length.
pub fn length_of(
    node: *const Node,
    name: []const u8,
    style: *const Style,
    whole: f32,
    default: f32,
) f32 {
    const said = node.attribute(name) orelse return default;
    const length = numbers.length_of(said) orelse return default;
    return length.px(style.font_size, whole) orelse default;
}
