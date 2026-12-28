//! An SVG `<text>` element drawn (SVG 1.1 Second Edition, 10): its characters and its
//! `<tspan>`s', each in its own style, set along a line from the text's `x` and `y`, a
//! `tspan` given its own `x` or `y` starting a new chunk there (10.4, 10.5), each chunk
//! moved as its `text-anchor` says (10.9.1). White space is taken as `xml:space`'s
//! default has it (10.15: newlines removed, tabs made spaces, those at the ends left
//! off and the rest run together). Each character is drawn in the stand-in face of its
//! family, weight and slant (stand_in.zig, the faces a PDF's fonts stand in with) at its
//! font size, filled as text is through the painter, with text's contrast; where a
//! pattern it's filled with has its cell to be drawn first, none of it is until then.
//! What's left
//! out: a list of positions past the first (each character's own `x`, `y`, `dx`, `dy`,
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
const Matrix = @import("../pdf/matrix.zig").Matrix;
const Painter = painter_mod.Painter;
const Style = svg_style.Style;

/// What drawing a text takes from the picture's walk: the document, the painter and its
/// paints, memory let go of when the text is drawn, and where the text is: its clip,
/// its transform and its viewport.
pub const Setting = struct {
    doc: *const svg_tree.Document,
    painter: *Painter,
    servers: *svg_paint.Servers,
    scratch: std.mem.Allocator,
    clip: painter_mod.Clip,
    ctm: Matrix,
    viewport: svg_style.Viewport,
};

/// A run of a text's characters in one style, white space taken as 10.15 asks, and
/// where it starts when its element gives a position of its own; then, laid out
/// (`place_chunk`), where it's set and how wide it is, and what it's filled with, null
/// for nothing.
const Piece = struct {
    style: *const Style,
    text: []const u8,
    x: ?f32,
    y: ?f32,
    dx: f32,
    dy: f32,
    at: [2]f32 = .{ 0, 0 },
    width: f32 = 0,
    fill: ?svg_paint.Inked = null,

    /// Whether its element places it, starting a chunk (10.4).
    fn placed(piece: *const Piece) bool {
        return piece.x != null or piece.y != null;
    }
};

/// A text's tspans open as its pieces are gathered: each element and its style.
const Open = struct { node: u32, style: *const Style, next: u32 };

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
    setting: *const Setting,
    node: u32,
    style: *const Style,
) error{OutOfMemory}!?svg_pattern.Cell {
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
    for (pieces.items) |*piece| {
        if (try inked(setting, piece)) |cell| return cell;
    }
    for (pieces.items) |*piece| try draw_piece(setting, piece);
    return null;
}

/// The text's pieces, in order: each run of characters in the style of the element it's
/// in, the first after an element's start placed where the element says.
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
    stack[0] = .{ .node = node, .style = style, .next = doc.nodes[node].first_child };
    var depth: u32 = 1;
    var placing: ?u32 = node; // The element whose position the next piece takes
    var spaced = true; // A space just set, or the text's start: the next is left off
    for (0..doc.nodes.len) |_| {
        if (depth == 0) break;
        const top = &stack[depth - 1];
        if (top.next == svg_tree.none) {
            depth -= 1;
            continue;
        }
        const child = top.next;
        top.next = doc.nodes[child].next_sibling;
        const kind = doc.nodes[child].kind;
        if (kind == .chars) {
            const written: u64 = doc.nodes[child].attributes.len;
            if (!setting.painter.budget.spend(written * laid_byte_work)) return;
            const text = try collapsed(setting.scratch, doc.nodes[child].attributes, &spaced);
            if (text.len == 0) continue;
            try pieces.append(setting.scratch, piece_of(doc, placing, top.style, text));
            placing = null;
        } else if (kind == .tspan and depth < stack.len) {
            if (!setting.painter.budget.spend(doc.element_work(child))) return;
            const own = try styled(setting, child, top.style);
            if (!own.displayed) continue;
            stack[depth] = .{ .node = child, .style = own, .next = doc.nodes[child].first_child };
            depth += 1;
            placing = child;
        }
    }
    assert(depth <= stack.len);
}

/// A piece of `text` in `style`, placed as `placing` says when it's given.
fn piece_of(
    doc: *const svg_tree.Document,
    placing: ?u32,
    style: *const Style,
    text: []const u8,
) Piece {
    assert(text.len > 0);
    const element = if (placing) |index| &doc.nodes[index] else null;
    const piece: Piece = .{
        .style = style,
        .text = text,
        .x = if (element) |e| first_of(e, "x") else null,
        .y = if (element) |e| first_of(e, "y") else null,
        .dx = if (element) |e| first_of(e, "dx") orelse 0 else 0,
        .dy = if (element) |e| first_of(e, "dy") orelse 0 else 0,
    };
    assert(piece.text.len > 0);
    return piece;
}

/// The first length of an element's list of positions (10.4), in user units.
fn first_of(element: *const svg_tree.Node, name: []const u8) ?f32 {
    const text = element.attribute(name) orelse return null;
    var s: numbers.Scanner = .{ .text = text };
    const length = s.length() orelse return null;
    return length.px(numbers.font_size_default, 0);
}

/// A tspan's style, kept in the scratch.
fn styled(
    setting: *const Setting,
    node: u32,
    parent: *const Style,
) error{OutOfMemory}!*const Style {
    const doc = setting.doc;
    assert(doc.nodes[node].kind == .tspan);
    const declared: svg_style.Declared =
        .of(doc.nodes[node].element(), doc.sheet, setting.painter.budget);
    const style = try setting.scratch.create(Style);
    style.* = svg_style.computed(parent, &declared, setting.viewport);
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
    if (pieces[0].x) |x| pen[0] = x;
    if (pieces[0].y) |y| pen[1] = y;
    var width: f32 = 0;
    for (pieces, 0..) |*piece, index| {
        if (index > 0) width += piece.dx;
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
        pen[0] += piece.dx;
        pen[1] += piece.dy;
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
fn inked(setting: *const Setting, piece: *Piece) error{OutOfMemory}!?svg_pattern.Cell {
    assert(piece.fill == null);
    const style = piece.style;
    const face: Face = .of(style);
    if (!style.visible or !(face.scale > 0)) return null;
    const metrics = truetype.vertical_metrics(face.info);
    const placed: svg_paint.Placed = .{
        .box = .{
            .x0 = piece.at[0],
            .y0 = piece.at[1] - @as(f32, @floatFromInt(metrics.ascent)) * face.scale,
            .x1 = piece.at[0] + piece.width,
            .y1 = piece.at[1] - @as(f32, @floatFromInt(metrics.descent)) * face.scale,
        },
        .ctm = setting.ctm,
        .viewport = setting.viewport,
    };
    const opacity = style.fill_opacity;
    switch (try setting.servers.ready(setting.painter, style.fill, opacity, &placed)) {
        .ink => |ink| piece.fill = ink,
        .nothing => {},
        .cell => |cell| return cell,
    }
    return null;
}

/// A piece's characters drawn from where it's placed along the line, in what it's
/// filled with.
fn draw_piece(setting: *const Setting, piece: *const Piece) error{OutOfMemory}!void {
    assert(setting.painter.glyph_path.points.items.len == 0);
    const fill = piece.fill orelse return;
    const face: Face = .of(piece.style);
    assert(face.scale > 0); // As `inked` checks
    const paint: painter_mod.Paint = .{
        .fill = fill.ink,
        .fill_alpha = fill.alpha,
        .clip = setting.clip,
    };
    var outlines = std.heap.ArenaAllocator.init(setting.scratch);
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
        if (!setting.painter.budget.spend(work)) return;
        // `.notdef`, a character the face hasn't, is drawn as nothing, as a PDF's is
        if (glyph != 0 and outline.len > 0) {
            const at: Matrix = .{ .a = face.scale, .d = -face.scale, .e = x, .f = piece.at[1] };
            const glyph_path = setting.painter.glyph_path;
            text_draw.trace(glyph_path, setting.painter.budget, outline, at.then(setting.ctm));
            setting.painter.paint_glyph(&paint);
            setting.painter.glyph_path.clear();
        }
        x += face.advance(c.cp);
    }
    assert(setting.painter.glyph_path.points.items.len == 0);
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
        .{ .style = &style, .text = "a ", .x = null, .y = null, .dx = 0, .dy = 0 },
        .{ .style = &style, .text = " ", .x = null, .y = null, .dx = 0, .dy = 0 },
    };
    trim_end(&pieces);
    try std.testing.expectEqualStrings("a", pieces[0].text);
    try std.testing.expectEqualStrings("", pieces[1].text);
    style.font_size = 0;
    try std.testing.expectEqual(@as(f32, 0), advance_of(&pieces[0]));
}
