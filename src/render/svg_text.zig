//! An SVG `<text>` element laid out (SVG 1.1 Second Edition, 10), for what draws it
//! (`draw`) and what finds its words (`characters_of`, for svg_words.zig): its characters and its
//! `<tspan>`s', each in its own style, set along a line from the text's `x` and `y`, a
//! `tspan` given its own `x` or `y` starting a new chunk there (10.4, 10.5), each chunk
//! moved as its `text-anchor` says (10.9.1). White space is taken as `xml:space`'s
//! default has it (10.15: newlines removed, tabs made spaces, those at the ends left
//! off and the rest run together). Each character is drawn in the stand-in face of its
//! family, weight and slant (stand_in.zig, the faces a PDF's fonts stand in with) at its
//! font size, filled as text is through the painter, with text's contrast; where a
//! pattern it's filled with has its cell to be drawn first, none of it is until then.
//! What's left out: a list of positions past the first (each character's own `x`, `y`, `dx`, `dy`,
//! `rotate`), `textPath`, vertical text, kerning and letter or word spacing, a text's
//! stroke, decorations, and the document's own fonts (20): each character is set in the
//! stand-in face.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");
const unicode = @import("../text/unicode.zig");
const numbers = @import("../gfx/svg_numbers.zig");
const truetype = @import("../gfx/truetype.zig");
const painter_mod = @import("painter.zig");
const stand_in = @import("stand_in.zig");
const text_font = @import("../pdf/text_font.zig");
const text_draw = @import("text_draw.zig");
const svg_paint = @import("svg_paint.zig");
const svg_pattern = @import("svg_pattern.zig");
const svg_style = @import("svg_style.zig");
const svg_tree = @import("svg_tree.zig");
const matrix = @import("../pdf/matrix.zig");
const pdf_text = @import("../pdf/text.zig");
const Budget = @import("../gfx/work_budget.zig").Budget;
const Matrix = matrix.Matrix;
const Painter = painter_mod.Painter;
const Style = svg_style.Style;

/// What laying a text out takes from the picture's walk: the document, the budget its
/// work is charged to, memory let go of when the text is done with, and its viewport.
pub const Setting = struct {
    doc: *const svg_tree.Document,
    budget: *Budget,
    scratch: std.mem.Allocator,
    viewport: svg_style.Viewport,
};

/// What drawing one takes besides: the painter, its paints, and the text's clip and its
/// transform.
pub const Painting = struct {
    setting: Setting,
    painter: *Painter,
    servers: *svg_paint.Servers,
    clip: painter_mod.Clip,
    ctm: Matrix,
};

/// A run of a text's characters in one style, white space taken as 10.15 asks, and
/// where it starts when an element it begins gives a position (`Place`); then, laid out
/// (`place_chunk`), where it's set and how wide it is, and what it's filled with, null
/// for nothing.
const Piece = struct {
    style: *const Style,
    text: []const u8,
    place: Place,
    at: [2]f32 = .{ 0, 0 },
    width: f32 = 0,
    fill: ?svg_paint.Inked = null,

    /// Whether an element it begins places it, starting a chunk (10.4).
    fn placed(piece: *const Piece) bool {
        return piece.place.x != null or piece.place.y != null;
    }

    /// The box of a piece placed, set in `face`: as wide as its characters move the pen,
    /// from the face's ascent to its descent.
    fn box(piece: *const Piece, face: Face) matrix.Box {
        assert(!(piece.width < 0));
        const metrics = truetype.vertical_metrics(face.info);
        assert(metrics.ascent >= metrics.descent);
        return .{
            .x0 = piece.at[0],
            .y0 = piece.at[1] - @as(f32, @floatFromInt(metrics.ascent)) * face.scale,
            .x1 = piece.at[0] + piece.width,
            .y1 = piece.at[1] - @as(f32, @floatFromInt(metrics.descent)) * face.scale,
        };
    }
};

/// Where an element puts its first character (10.5), in user units: `x` and `y` where a
/// chunk starts, `dx` and `dy` how far on from there or from the character before.
const Place = struct {
    x: ?f32 = null,
    y: ?f32 = null,
    dx: f32 = 0,
    dy: f32 = 0,

    /// What `element`, styled `style`, says over `place`, what those it's in say: of the
    /// elements a character starts, the innermost that gives a position gives its own.
    fn with(
        place: Place,
        element: *const svg_tree.Node,
        style: *const Style,
        viewport: svg_style.Viewport,
    ) Place {
        assert(element.kind == .text or element.kind == .tspan);
        assert(style.font_size >= 0);
        return .{
            .x = first_of(element, "x", style, viewport.width) orelse place.x,
            .y = first_of(element, "y", style, viewport.height) orelse place.y,
            .dx = first_of(element, "dx", style, viewport.width) orelse place.dx,
            .dy = first_of(element, "dy", style, viewport.height) orelse place.dy,
        };
    }
};

/// A text's elements open as its pieces are gathered: each one's style, its next child,
/// and where its first character goes, which is the piece after the `before` there were.
const Open = struct {
    style: *const Style,
    next: u32,
    place: Place,
    before: u32,

    /// Where a piece of its own goes, `count` of the text's gathered by now.
    fn place_after(open: *const Open, count: u32) Place {
        assert(count >= open.before);
        assert(open.style.font_size >= 0);
        return if (count == open.before) open.place else .{};
    }
};

/// The work laying out a byte of a text takes: read and its white space taken, its
/// character's glyph and advance looked up in the face, each a read or two past the
/// cache.
const laid_byte_work = 400;
/// The work drawing a character takes before its shape is painted: its glyph found, and
/// each point of its outline read and traced.
const glyph_work = 4_000;
const glyph_point_work = 300;

/// Draws text `node`, styled `style`, its own pieces' memory in the setting's scratch:
/// or, when a pattern it's filled with has its cell to be drawn first, nothing, and the
/// cell, to be drawn before the text is asked for again. Each asking is charged for the
/// text laid out; unpaid, nothing more of the picture is drawn, the text neither.
pub fn draw(
    painting: *const Painting,
    node: u32,
    style: *const Style,
) error{OutOfMemory}!?svg_pattern.Cell {
    assert(painting.setting.budget == painting.painter.budget);
    const pieces = try laid(&painting.setting, node, style);
    for (pieces) |*piece| {
        if (try inked(painting, piece)) |cell| return cell;
    }
    for (pieces) |*piece| try draw_piece(painting, piece);
    return null;
}

/// Text `node`'s characters, styled `style`, that can be seen, in the order they're set,
/// added to `chars`, in the setting's scratch, as a PDF page's are (pdf/text.zig): each
/// its advance wide and its face's ascent and descent high, `ctm` taking it there, y up.
/// One filled with nothing is there too, as a picture of a page has its words set over
/// it so.
pub fn characters_of(
    setting: *const Setting,
    node: u32,
    style: *const Style,
    ctm: Matrix,
    chars: *std.ArrayList(pdf_text.Char),
) error{OutOfMemory}!void {
    const before = chars.items.len;
    assert(setting.doc.nodes[node].kind == .text);
    for (try laid(setting, node, style)) |*piece| {
        const face: Face = .of(piece.style);
        if (!piece.style.visible or !(face.scale > 0)) continue;
        var across: matrix.Box = piece.box(face);
        var characters: unicode.Characters = .{ .text = piece.text };
        // Bounded: each pass takes a character of the piece
        while (characters.next()) |c| {
            across.x1 = across.x0 + face.advance(c.cp);
            const box = ctm.bounds(across);
            const size = box.y1 - box.y0;
            across.x0 = across.x1;
            if (!(size > 0) or !std.math.isFinite(size)) continue; // No height to be found at
            try chars.append(setting.scratch, .{
                .code_point = c.cp,
                .x0 = box.x0,
                .y0 = box.y0,
                .x1 = box.x1,
                .y1 = box.y1,
                .size = size,
            });
        }
    }
    assert(chars.items.len >= before);
}

/// Text `node`'s pieces, styled `style`, laid out in the setting's scratch: each placed.
fn laid(
    setting: *const Setting,
    node: u32,
    style: *const Style,
) error{OutOfMemory}![]Piece {
    assert(setting.doc.nodes[node].kind == .text);
    var pieces: std.ArrayList(Piece) = .empty;
    try gather(setting, node, style, &pieces);
    trim_end(pieces.items);
    var pen: [2]f32 = .{ 0, 0 };
    var first: u32 = 0;
    const count: u32 = @intCast(pieces.items.len);
    // Each chunk from a piece placed by its element to the next
    for (0..count) |_| {
        if (first == count) break;
        var end = first + 1;
        while (end < count and !pieces.items[end].placed()) end += 1;
        place_chunk(pieces.items[first..end], &pen);
        first = end;
    }
    assert(first == count);
    return pieces.items;
}

/// The text's pieces, in order: each run of characters in the style of the element it's
/// in, the first of an element placed where it, or one it's in, says. A link's (`<a>`)
/// are the text's as a `tspan`'s are, but it gives no place (10.5, 17.1).
fn gather(
    setting: *const Setting,
    node: u32,
    style: *const Style,
    pieces: *std.ArrayList(Piece),
) error{OutOfMemory}!void {
    const doc = setting.doc;
    assert(doc.nodes[node].kind == .text);
    assert(pieces.items.len == 0);
    var stack: [svg_tree.depth_max]Open = undefined;
    const text_node = &doc.nodes[node];
    stack[0] = .{
        .style = style,
        .next = text_node.first_child,
        .place = Place.with(.{}, text_node, style, setting.viewport),
        .before = 0,
    };
    var depth: u32 = 1;
    var spaced = true; // A space just set, or the text's start: the next is left off
    // Each pass takes a node of the text, or ends one
    for (0..2 * doc.nodes.len) |_| {
        if (depth == 0) break;
        const top = &stack[depth - 1];
        if (top.next == svg_tree.none) {
            depth -= 1;
            continue;
        }
        const child = top.next;
        const count: u32 = @intCast(pieces.items.len);
        top.next = doc.nodes[child].next_sibling;
        const kind = doc.nodes[child].kind;
        if (kind == .chars) {
            const written: u64 = doc.nodes[child].attributes.len;
            if (!setting.budget.spend(written * laid_byte_work)) return;
            const text = try collapsed(setting.scratch, doc.nodes[child].attributes, &spaced);
            if (text.len == 0) continue;
            const place = top.place_after(count);
            const piece: Piece = .{ .style = top.style, .text = text, .place = place };
            try pieces.append(setting.scratch, piece);
        } else if ((kind == .tspan or kind == .a) and depth < stack.len) {
            if (!setting.budget.spend(doc.element_work(child))) return;
            const own = try styled(setting, child, top.style);
            if (!own.displayed) continue;
            const element = &doc.nodes[child];
            const round = top.place_after(count);
            stack[depth] = .{
                .style = own,
                .next = element.first_child,
                .place = if (kind == .a) round else round.with(element, own, setting.viewport),
                .before = count,
            };
            depth += 1;
        }
    }
    assert(depth == 0); // All of it gathered
}

/// The first length of an element's list of positions (10.4), in user units: its `em` of
/// its style's font size, its percentage of `whole`, the viewport's side.
// Assertions: it reads the file's own attribute, which may hold anything.
fn first_of(
    element: *const svg_tree.Node,
    name: []const u8,
    style: *const Style,
    whole: f32,
) ?f32 {
    const text = element.attribute(name) orelse return null;
    var s: numbers.Scanner = .{ .text = text };
    const length = s.length() orelse return null;
    return length.px(style.font_size, whole);
}

/// The style of an element in a text, kept in the scratch.
fn styled(
    setting: *const Setting,
    node: u32,
    parent: *const Style,
) error{OutOfMemory}!*const Style {
    const doc = setting.doc;
    assert(doc.nodes[node].kind == .tspan or doc.nodes[node].kind == .a);
    const style = try setting.scratch.create(Style);
    style.* = doc.style_of(node, parent, setting.viewport, setting.budget);
    assert(style.font_size >= 0);
    return style;
}

/// `raw`, its entities decoded, as 10.15 takes white space: newlines left out, tabs
/// made spaces, spaces run together, none after `spaced` says one was set.
fn collapsed(
    scratch: std.mem.Allocator,
    raw: []const u8,
    spaced: *bool,
) error{OutOfMemory}![]const u8 {
    var decoded: std.ArrayList(u8) = .empty;
    try xml.decode(&decoded, scratch, raw);
    assert(decoded.items.len <= raw.len); // An entity is longer than its character
    var kept: u32 = 0;
    for (decoded.items) |byte| {
        if (byte == '\n' or byte == '\r') continue;
        const space = byte == ' ' or byte == '\t';
        if (space and spaced.*) continue;
        decoded.items[kept] = if (space) ' ' else byte;
        kept += 1;
        spaced.* = space;
    }
    assert(kept <= decoded.items.len);
    return decoded.items[0..kept];
}

/// The spaces at the text's end left off (10.15), from its last pieces.
fn trim_end(pieces: []Piece) void {
    var index = pieces.len;
    for (0..pieces.len) |_| {
        index -= 1;
        const piece = &pieces[index];
        const length = piece.text.len;
        piece.text = std.mem.trimEnd(u8, piece.text, " ");
        assert(piece.text.len <= length);
        if (piece.text.len > 0) return;
    }
    assert(index == 0);
}

/// One chunk's pieces placed from where the first is, or where the last chunk ended,
/// moved back by its anchor: `pen` left where it ends.
fn place_chunk(pieces: []Piece, pen: *[2]f32) void {
    assert(pieces.len > 0);
    for (pieces[1..]) |*piece| assert(!piece.placed()); // A chunk ends at the next placed
    if (pieces[0].place.x) |x| pen[0] = x;
    if (pieces[0].place.y) |y| pen[1] = y;
    var width: f32 = 0;
    for (pieces, 0..) |*piece, index| {
        if (index > 0) width += piece.place.dx;
        piece.width = advance_of(piece);
        width += piece.width;
    }
    const shift: f32 = switch (pieces[0].style.anchor) {
        .start => 0,
        .middle => width / 2,
        .end => width,
    };
    pen[0] -= shift;
    for (pieces) |*piece| {
        pen[0] += piece.place.dx;
        pen[1] += piece.place.dy;
        piece.at = pen.*;
        pen[0] += piece.width;
    }
}

/// The face a style sets its characters in, and its units to user units.
const Face = struct {
    info: *const truetype.Info,
    scale: f32,

    fn of(style: *const Style) Face {
        const weight: text_font.Style = .{ .bold = style.bold, .italic = style.italic };
        const info = stand_in.face(style.family, weight);
        const em: f32 = @floatFromInt(truetype.units_per_em(info));
        assert(em > 0);
        assert(style.font_size >= 0);
        return .{ .info = info, .scale = style.font_size / em };
    }

    fn advance(face: Face, code_point: u32) f32 {
        const glyph = truetype.glyph_index(face.info, code_point);
        const metrics = truetype.horizontal_metrics(face.info, glyph);
        return @as(f32, @floatFromInt(metrics.advance)) * face.scale;
    }
};

/// How far a piece's characters move the pen.
fn advance_of(piece: *const Piece) f32 {
    const face: Face = .of(piece.style);
    var width: f32 = 0;
    var characters: unicode.Characters = .{ .text = piece.text };
    // Bounded: each pass takes a character of the piece
    while (characters.next()) |c| width += face.advance(c.cp);
    assert(characters.at == piece.text.len);
    assert(!(width < 0));
    return width;
}

/// What a piece placed is filled with, as its style says, kept in it (`Piece.fill`): a
/// pattern's cell instead, when that's to be drawn first. Nothing for one that isn't
/// seen.
fn inked(painting: *const Painting, piece: *Piece) error{OutOfMemory}!?svg_pattern.Cell {
    assert(piece.fill == null);
    assert(!(piece.width < 0)); // It's laid out
    const style = piece.style;
    const face: Face = .of(style);
    if (!style.visible or !(face.scale > 0)) return null;
    const placed: svg_paint.Placed = .{
        .box = piece.box(face),
        .ctm = painting.ctm,
        .viewport = painting.setting.viewport,
    };
    const opacity = style.fill_opacity;
    switch (try painting.servers.ready(painting.painter, style.fill, opacity, &placed)) {
        .ink => |ink| piece.fill = ink,
        .nothing => {},
        .cell => |cell| return cell,
    }
    return null;
}

/// A piece's characters drawn from where it's placed along the line, in what it's
/// filled with.
fn draw_piece(painting: *const Painting, piece: *const Piece) error{OutOfMemory}!void {
    assert(painting.painter.glyph_path.points.items.len == 0);
    const fill = piece.fill orelse return;
    const face: Face = .of(piece.style);
    assert(face.scale > 0); // As `inked` checks
    const paint: painter_mod.Paint = .{
        .fill = fill.ink,
        .fill_alpha = fill.alpha,
        .clip = painting.clip,
    };
    var outlines = std.heap.ArenaAllocator.init(painting.setting.scratch);
    defer outlines.deinit();
    var x = piece.at[0];
    var characters: unicode.Characters = .{ .text = piece.text };
    // Bounded: each pass takes a character of the piece
    while (characters.next()) |c| {
        _ = outlines.reset(.retain_capacity);
        const glyph = truetype.glyph_index(face.info, c.cp);
        const outline = try truetype.glyph_shape(
            face.info,
            outlines.allocator(),
            glyph,
            painter_mod.outline_points_max,
        );
        const work = glyph_work + @as(u64, outline.len) * glyph_point_work;
        if (!painting.painter.budget.spend(work)) return;
        // `.notdef`, a character the face hasn't, is drawn as nothing, as a PDF's is
        if (glyph != 0 and outline.len > 0) {
            const at: Matrix = .{ .a = face.scale, .d = -face.scale, .e = x, .f = piece.at[1] };
            const glyph_path = painting.painter.glyph_path;
            text_draw.trace(glyph_path, painting.painter.budget, outline, at.then(painting.ctm));
            painting.painter.paint_glyph(&paint);
            painting.painter.glyph_path.clear();
        }
        x += face.advance(c.cp);
    }
    assert(painting.painter.glyph_path.points.items.len == 0);
}

/// The places a text's words are set at, each its first piece's, as `markup` draws it.
fn test_places(alloc: std.mem.Allocator, markup: []const u8) ![]const [2]f32 {
    var budget: Budget = .{ .left = 1 << 40 };
    const doc = (try svg_tree.parse(alloc, markup, &.{}, &budget)).?;
    const viewport: svg_style.Viewport = .{ .width = 200, .height = 100 };
    const setting: Setting = .{
        .doc = &doc,
        .viewport = viewport,
        .scratch = alloc,
        .budget = &budget,
    };
    const node = for (doc.nodes, 0..) |*node, index| {
        if (node.kind == .text) break @as(u32, @intCast(index));
    } else return error.TestUnexpectedResult;
    const style = doc.style_of(node, &.{}, viewport, &budget);
    const pieces = try laid(&setting, node, &style);
    assert(budget.left > 0); // All of it read
    assert(pieces.len > 0);
    const places = try alloc.alloc([2]f32, pieces.len);
    for (places, pieces) |*place, *piece| place.* = piece.at;
    return places;
}

test "words are placed by their element, else by the text they're in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cases = [_]struct { []const u8, [2]f32 }{
        .{ "<text x='10' y='20'>a</text>", .{ 10, 20 } },
        .{ "<text x='10' y='20'><tspan>a</tspan></text>", .{ 10, 20 } },
        .{ "<text x='10' y='20'> <tspan x='30'><tspan dy='4'>a</tspan></tspan></text>", .{
            30, 24,
        } },
        .{ "<text x='10' y='20'><tspan x='70'/><tspan x='80'> </tspan>a</text>", .{ 10, 20 } },
        .{ "<text x='50%' y='50%'>a</text>", .{ 100, 50 } },
        .{ "<text font-size='10' x='2em' y='4ex'><tspan font-size='30' dx='1em'>a" ++
            "</tspan></text>", .{ 50, 20 } },
    };
    for (cases) |case| {
        const markup = try std.fmt.allocPrint(alloc, "<svg>{s}</svg>", .{case[0]});
        const places = try test_places(alloc, markup);
        try std.testing.expectEqual(@as(usize, 1), places.len);
        for (case[1], places[0]) |wanted, at| {
            try std.testing.expectApproxEqAbs(wanted, at, 0.001);
        }
    }
}

test "every word of a text is set, however many elements it's in, a link's among them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const places = try test_places(arena.allocator(), "<svg><text x='10' y='20'>" ++
        "<tspan>a</tspan><tspan>b</tspan><tspan>c</tspan><tspan>d</tspan><tspan>e</tspan>" ++
        "<a x='90'><tspan>f</tspan>g</a>h</text></svg>");
    try std.testing.expectEqual(@as(usize, 8), places.len);
    for (places[0..7], places[1..]) |before, after| {
        try std.testing.expect(after[0] > before[0]); // Each after the last, along the line
        try std.testing.expect(after[0] < 200);
        try std.testing.expectEqual(@as(f32, 20), after[1]);
    }
}

test "white space is taken as xml:space's default takes it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var spaced = true;
    const kept = try collapsed(alloc, "  Hello\n\t there ", &spaced);
    try std.testing.expectEqualStrings("Hello there ", kept);
    try std.testing.expectEqualStrings("&b", try collapsed(alloc, " &amp;b", &spaced));
    try std.testing.expect(!spaced);
    var style: Style = .{};
    var pieces = [_]Piece{
        .{ .style = &style, .text = "a ", .place = .{} },
        .{ .style = &style, .text = " ", .place = .{} },
    };
    trim_end(&pieces);
    try std.testing.expectEqualStrings("a", pieces[0].text);
    try std.testing.expectEqualStrings("", pieces[1].text);
    style.font_size = 0;
    try std.testing.expectEqual(@as(f32, 0), advance_of(&pieces[0]));
}
