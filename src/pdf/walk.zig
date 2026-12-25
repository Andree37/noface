//! A page's content walked (ISO 32000-1, 8.4, 8.10 and 9): its operators read in turn
//! with the graphics state, each decided by one switch on the operator. Those that
//! place text are interpreted here alone: `q` and `Q`, `cm`, forms (`Do`), fonts (`Tf`)
//! and the text operators (text_state.zig). The renderer draws a page (render/page.zig)
//! and text extraction reads it (text.zig) each through this one walk, with a sink of
//! its own for what it does with the rest, and each glyph's characters are collected
//! here, as it's placed: so the two place every character by the same steps on the
//! same numbers, and a highlight saved by its characters' places in one is found in
//! the other, whichever of them changes.
//!
//! A walk keeps a `Graphics(Font, Paint)`: `Font` how its sink sets text, its text's font
//! as its `text`, and `Paint` the sink's own part of the state. Its sink has:
//!   `font(sink, named) !?*Font`: the font the resources name, `named` as they give it;
//!   `glyph(sink, gs, placed) !?GlyphDescription`: a glyph placed, its characters
//!     already collected: drawn by the sink, or a Type 3 glyph's description handed back,
//!     which the walk runs as it runs a form (9.6.5), before the next glyph is placed;
//!   `command(sink, gs, resources, command) !void`: what the content asks drawn, each
//!     operator's operands read into a `Command` of its own;
//!   `color(sink, gs, resources, color) !void`: a colour set;
//!   `ink_ready(sink, gs) !?Cell`: before an operator paints, the inks it paints in made
//!     ready: a tiling pattern's cell handed back, which the walk runs as it runs a form,
//!     in a state of its own, then reads the operator again;
//!   `cell_begun(sink, gs) !void`: the cell handed back last begun, the state it
//!     starts in `gs`, for the sink to set its own part of;
//!   `cell_ended(sink) !?Cell`: the innermost cell begun has ended: the same cell
//!     handed back to be run again, or none;
//!   `graphics_state(sink, gs, parameters) !?Ref`: a graphics state parameter
//!     dictionary set (`gs`, 8.4.5), but for its font, which the walk sets; or with it
//!     the form of a soft mask's group handed back (11.6.5.2), which the walk runs as it
//!     runs a form, from the state it's set in;
//!   `mask_begun(sink, gs) !void`, `mask_ended(sink, under) !void`: that group begun,
//!     clipped to its box, and ended, `under` the state the mask was set in;
//!   `group_begun(sink, gs, group) !void`, `group_ended(sink, under) !void`: a form that
//!     is a transparency group (11.6.6), its `/Group` dictionary `group`, begun, clipped
//!     to its box, and ended, `under` the state that painted it.
//!
//! Every turn of the walk, an operator read or a glyph placed, and every byte of content
//! it reads is charged to the page's work (`turn_work`, `byte_work`), its caller's
//! budget: a page drawn charges its drawing to the same (render/page_work.zig
//! `page_work_max`), its text read only this (text.zig `text_work_max`). Once it's
//! spent, each content being read is left as though it ended there, so a page of
//! millions of operators that draw nothing takes the device's time for a page at most,
//! what it drew and the characters it placed by then kept: the characters a walk
//! collects are always the first of those a walk with more to spend collects. Cells and
//! masks' groups, which only drawing runs, are counted apart from forms
//! (`drawn_walked_max`), so the drawing and the text read refuse the same forms.
const std = @import("std");
const assert = std.debug.assert;
const object = @import("object.zig");
const content = @import("content.zig");
const document = @import("document.zig");
const test_files = @import("test_files.zig");
const xref = @import("xref.zig");
const text_font = @import("text_font.zig");
const text_state = @import("text_state.zig");
const matrix = @import("matrix.zig");
const optional = @import("optional.zig");
const work_budget = @import("../gfx/work_budget.zig");
const device = @import("../model/device.zig");
const Budget = work_budget.Budget;
const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;
const Matrix = matrix.Matrix;

/// Forms, Type 3 glyphs, pattern cells and soft masks' groups drawn inside each other
/// this deep at most: deeper ones are passed over.
pub const forms_depth_max = 8;
/// Graphics states saved (`q`) at once, at most; past it a `q` saves nothing.
const saved_max = 64;
/// The most a page's content stream may hold once unpacked.
pub const content_size_max = 32 << 20;
/// The most bytes of forms a page's walk reads, each form counted each time it's drawn:
/// an eighth of the most one content stream holds, past any real page's forms (a
/// symbol drawn a thousand times is a few hundred kilobytes). Past it a form isn't
/// drawn, so a few small forms each drawing the next many times can't make a page's
/// work their product, a page read in seconds on the device; every operator the walk
/// reads is one of these bytes, a glyph description's or the page's own.
const forms_walked_max = content_size_max / 8;
/// The most bytes of Type 3 glyph descriptions a page's walk reads, each counted each
/// time it's run: half of what one content stream holds, a dense page's ten thousand
/// glyphs of a kilobyte and a half each (a page set in a font of outlines runs about
/// 6000 of 1.2 KB), so a page of text in a Type 3 font is drawn whole. Past it a glyph
/// isn't drawn. Apart from the forms', so neither leaves the other none.
const glyphs_walked_max = content_size_max / 2;
/// The most bytes of tiling patterns' cells and soft masks' groups a page's walk reads,
/// each counted each time it's run: as many as of forms, and apart from them, as only
/// drawing runs them (a page's text is none of theirs), so the text read and the
/// drawing have the same forms' bytes left at each `Do` and refuse the same forms.
pub const drawn_walked_max = content_size_max / 8;
/// The most bytes of any one kind a walk reads.
const kinds_walked_most = @max(forms_walked_max, glyphs_walked_max, drawn_walked_max);

/// What a walk reads content of, each its own bytes left (`Walk.left`): forms `Do`
/// draws, Type 3 glyphs' descriptions, and cells and masks' groups, which only drawing
/// runs.
const Kind = enum { forms, glyphs, drawn };

/// The most bytes of `kind` a page's walk reads.
fn walked_max(kind: Kind) u64 {
    return switch (kind) {
        .forms => forms_walked_max,
        .glyphs => glyphs_walked_max,
        .drawn => drawn_walked_max,
    };
}
/// The work one turn of the walk takes, an operator read and done or a glyph placed,
/// beside the bytes it reads (`byte_work`) and what a sink draws of it, which it charges
/// itself: measured on the Paperwhite (12th generation), where a piece is 62.5 ns
/// (`device.draw_work_per_ms`), by tools/walk_bench.zig, built with the app's own
/// safety checks. Pages of 256 KB each of one kind of operator that draws nothing
/// (`q Q`, `BT ET`, `cm`, `w`, `g`, `m n`, `m l n` of decimals, a word no PDF names,
/// thirty-two numbers before a `q`, invisible glyphs), the slower of drawing each and
/// reading its text: 401 ns a turn of 1.2 bytes (glyphs) to 6807 ns one of 89 (the
/// numbers), 679 ns a `q` or a `Q`. Fitted with `byte_work` as the least that covers
/// every kind, a whole piece a byte: 7 pieces (437.5 ns) a turn, `q Q` within 2% of it,
/// so the budget sees more than is done, never less.
pub const turn_work = 7;
/// The work reading one byte of content takes, its numbers and names parsed into
/// operands: in the same fit, 2 pieces (125 ns), a least-squares fit over the kinds
/// giving 71 ns past a turn of 538, which a piece a byte would leave a `cm`'s and the
/// numbers' turns short of; a comment's or white space's bytes are charged as much.
pub const byte_work = 2;
/// A character's box reaches this share of its font's height below the baseline, the
/// rest above it: a descender's room.
const below_share = 0.2;
/// The line width and miter limit a page starts with (8.4.1, table 52), taken for an
/// operand that isn't a number.
const line_width_default = 1;
const miter_limit_default = 10;

/// One character placed on the page: its box in page units, y up, and the way its font
/// sets it, which its text is read along.
pub const Char = struct {
    code_point: u21,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    size: f32, // Its height on the page, the font size as drawn
    writing: text_font.Writing = .horizontal,
};

/// A page's characters, collected as the walk places its glyphs, in the order its
/// content places them, invisible ones too.
pub const Collector = struct {
    alloc: std.mem.Allocator,
    list: std.ArrayList(Char) = .empty,
    /// The bytes of content the walk read to place them, counted as it starts each:
    /// its page's, and each form's each time it's drawn. What a page's text cost to
    /// read, so a book's open can bound what reading all of them costs.
    bytes_walked: u64 = 0,

    /// Glyph `placed`'s characters, `ctm` taking its user space to the page's own
    /// units: the current transformation of a walk that starts at none.
    fn add(
        collector: *Collector,
        placed: text_state.Placed,
        ctm: Matrix,
    ) error{OutOfMemory}!void {
        const count = collector.list.items.len;
        const through = placed.through(ctm);
        try place(collector.alloc, &collector.list, placed.glyph, through.trm, through.end);
        assert(collector.list.items.len >= count);
        assert(collector.list.items.len - count <= text_font.chars_max);
    }
};

/// The graphics state a walk keeps: the transformations and the text state this reads,
/// the font a sink sets text in, and the sink's own `Paint`, all saved by `q` together.
pub fn Graphics(comptime Font: type, comptime Paint: type) type {
    comptime {
        if (!@hasField(Font, "text")) @compileError("a sink's font holds its text's font");
        assert(@FieldType(Font, "text") == text_font.Font);
    }
    return struct {
        /// User space to the device's: the page's units through the device's matrix.
        ctm: Matrix,
        /// User space to the page's own units: the same steps from none, so the
        /// characters are placed alike on any device.
        page_ctm: Matrix = .{},
        /// The default space of the content stream being read, in the page's units:
        /// none on the page, a form's own as it's drawn. A pattern is placed in it
        /// (8.7.3.1).
        stream_space: Matrix = .{},
        text: text_state.State = .{},
        /// Set with `text.font`, its text's font, or with neither.
        font: ?*Font = null,
        paint: Paint,
    };
}

/// A point as an operator gives it, in user space.
pub const Point = struct { x: f32, y: f32 };

/// How a path's inside is found when it's filled or clipped (8.5.3.3).
pub const Rule = enum { nonzero, even_odd };

/// What a painting operator does with the path (8.5.3): closes it first or not, fills
/// it by a rule or not, strokes it or not. `n` does none, ending the path. Then clips
/// what's drawn after it to the path, by the rule `W` or `W*` asked for it (8.5.4).
pub const Painting = struct {
    close: bool,
    fill: ?Rule,
    stroke: bool,
    clip: ?Rule,
};

/// Which colour a colour operator sets: the fill's, or the stroke's.
pub const Target = enum { fill, stroke };

/// The device spaces `g`, `rg` and `k` set with their colour.
const DeviceSpace = enum { gray, rgb, cmyk };

/// A colour set (8.6.8): its components, in the device space the operator names, or
/// in the target's current space (`sc`, `scn`).
pub const Color = struct {
    target: Target,
    space: ?DeviceSpace,
    components: []const Object,
};

/// A cubic Bézier curve's points (8.5.2.2): the first control point null for `v`,
/// which takes the current point for it.
pub const Curve = struct { control_first: ?Point, control_second: Point, to: Point };

/// A rectangle `re` adds as a closed subpath of its own (8.5.2.1).
pub const Rectangle = struct { x: f32, y: f32, width: f32, height: f32 };

/// A line's cap (8.4.3.3), by `J`'s number: 1 round, 2 square, any other butt.
pub const LineCap = enum {
    butt,
    round,
    square,

    pub fn of(number: f64) LineCap {
        if (number == 1) return .round;
        if (number == 2) return .square;
        return .butt;
    }
};

/// A line's join (8.4.3.4), by `j`'s number: 1 round, 2 bevel, any other miter.
pub const LineJoin = enum {
    miter,
    round,
    bevel,

    pub fn of(number: f64) LineJoin {
        if (number == 1) return .round;
        if (number == 2) return .bevel;
        return .miter;
    }
};

/// The most lengths a dash pattern may give; a longer one is drawn solid.
pub const dash_lengths_max = 16;

/// A dash pattern (8.4.3.6): its lengths, on and off in turn, and its phase. None for
/// a solid line, as one past `dash_lengths_max` or not an array is drawn.
pub const Dash = struct {
    lengths: [dash_lengths_max]f32,
    count: u32,
    phase: f32,

    /// The pattern `array` and `phase` give, as `d` and a graphics state's `/D` do; a
    /// length that isn't a number is none.
    // Assertions: a reading of the content's operands, any of which may be anything.
    pub fn of(array: Object, phase: Object) Dash {
        var dash: Dash = .{ .lengths = undefined, .count = 0, .phase = number_or(phase, 0) };
        if (array != .array or array.array.len > dash_lengths_max) return dash;
        for (array.array, 0..) |length, index| {
            dash.lengths[index] = number_or(length, 0);
        }
        dash.count = @intCast(array.array.len);
        return dash;
    }
};

/// A tiling pattern's cell (8.7.3.2), as a sink hands it back to be run when a colour
/// set names its pattern: its content stream, by reference, unpacked by the sink into
/// memory of the cell's own (`content_of`), the matrix from its space to the device
/// it's drawn on, its resources, null for none, when it takes those of the content
/// setting it, and whether it's uncoloured, a shape whose own colour operators are
/// ignored. It's drawn in a graphics state of its own, as content in its pattern's
/// space begins one (8.7.3.1), not the one that set it.
pub const Cell = struct {
    ref: object.Ref,
    content: Content,
    matrix: Matrix,
    resources: ?Dict,
    uncolored: bool,
};

/// What the content asks a sink to draw or set, each operator's operands already read:
/// path building and painting (8.5), the line's state (8.4), colour spaces (8.6.8) and
/// pictures (8.9). A colour set is the sink's `color`, which may hand back a cell.
pub const Command = union(enum) {
    move_to: Point,
    line_to: Point,
    curve_to: Curve,
    rectangle: Rectangle,
    close,
    painting: Painting,
    line_width: f32,
    line_cap: LineCap,
    line_join: LineJoin,
    miter_limit: f32,
    dash: Dash,
    /// `cs` or `CS`: the space the resources name, or a device space by name.
    color_space: struct { target: Target, name: Object },
    /// `Do` naming a picture: its stream, read once a page.
    image: xref.Stream,
    /// `BI`: an inline picture.
    inline_image: content.Inline,
    /// `sh`: the shading the resources name so, painted over the clip (8.7.4.2).
    shading: Object,
    /// `ET`: the text object ended, where the glyphs set in a clipping mode since `BT`
    /// are added to the clip (9.3.6, 9.4.1).
    text_end,
    /// `q`, or a form or a cell begun: the graphics state saved, the sink's part with it.
    save,
    /// `Q`, or a form or a cell ended: the state saved last put back, as each `save` is
    /// once.
    restore,
};

/// The page's content streams, each unpacked into `work`, in order: `/Contents` may be
/// one stream or an array of them, which the walk reads one after another as one
/// (7.8.2), never joined into a copy.
pub fn page_contents(
    doc: *Document,
    work: std.mem.Allocator,
    page: document.Page,
) error{OutOfMemory}![]const []const u8 {
    const contents = page.dict.get("Contents") orelse return &.{};
    const given = try doc.deref(contents); // An array may be given by reference too
    const refs: []const Object = switch (given) {
        .array => |array| array,
        .dict => &.{contents}, // A stream's dictionary: the stream `contents` refers to
        .null, .boolean, .integer, .real, .name, .string, .ref => return &.{}, // No stream
    };
    const streams = try work.alloc([]const u8, refs.len);
    var count: u32 = 0;
    // What the parts may still unpack to: the page's content is one stream however
    // it's divided (7.8.2), held to `content_size_max` together, so a part past what's
    // left is too large, passed over, never more than the page's memory was meant for.
    // A part takes the more of what it unpacks to and what its filters read to make it
    // (`StreamBytes.read`), each filter's input once: parts unpacking to nothing, or one
    // named over and over, are no endless work, and a real page's parts, which make more
    // than they read, are held to what they make
    var size_left: u32 = content_size_max;
    for (refs) |part| {
        if (part != .ref) continue;
        if (size_left == 0) break; // Every part after is too large
        // A broken part, or too large, passed over: the rest read
        const unpacked = try doc.stream_bytes(work, part.ref, size_left) orelse continue;
        const taken = @max(unpacked.bytes.len, unpacked.read);
        size_left -= @intCast(@min(size_left, taken));
        assert(count < streams.len); // A stream for each part at most
        streams[count] = unpacked.bytes;
        count += 1;
    }
    assert(count <= refs.len);
    assert(size_left <= content_size_max);
    return streams[0..count];
}

/// A Type 3 glyph's description (9.6.5), as a sink hands it back to be run: its content
/// stream, by reference, the matrix from its glyph space to text space, and the font's
/// own resources, null for none, when it takes those of the content showing it.
pub const GlyphDescription = struct {
    ref: object.Ref,
    matrix: Matrix,
    resources: ?Dict,
};

/// What a frame reads: the page's content, a form's, a Type 3 glyph's description, a
/// tiling pattern's cell, or a soft mask's group.
const Source = enum { page, form, glyph, pattern, mask };

/// A content stream being read: its operators, resources and the states `q` saved.
fn Frame(comptime State: type) type {
    // The state a walk keeps, its sink's in it
    const font = @typeInfo(@typeInfo(@FieldType(State, "font")).optional.child).pointer.child;
    const paint = @FieldType(State, "paint");
    if (State != Graphics(font, paint)) @compileError("a walk keeps a `Graphics`");
    // Saved whole by `q`: the sink's part a value of its own, not a pointer to its memory
    comptime assert(@typeInfo(paint) != .pointer);
    return struct {
        reader: content.Reader,
        resources: Dict,
        source: Source,
        /// The stream it reads, a form's or a glyph's, by object number; null for the
        /// page's own content.
        stream: ?u32,
        /// It reads a glyph's description, a pattern's cell or a soft mask's group, or is
        /// drawn inside one: the text it places draws them, none of it the page's
        /// characters.
        not_page_text: bool,
        /// It reads a form that is a transparency group (11.6.6), begun as one.
        group: bool = false,
        /// It reads an uncoloured glyph's description (`d1`), or is drawn inside one:
        /// a shape painted in the colour the glyph is shown in, its own colour
        /// operators ignored (9.6.5).
        uncolored: bool,
        gs: State,
        saved: [saved_max]State = undefined,
        depth: u32 = 0,
        machine: text_state.Machine = .{},
        /// The text-showing operator whose glyphs are being placed, one a turn.
        show: ?text_state.Show = null,
        /// The clip `W` or `W*` asked of the path its content builds, handed with the
        /// painting that ends that path (8.5.4): its own, so a `W` no painting follows
        /// ends with the content it's in, as the state that content set does (8.10.1).
        clip: ?Rule = null,
        /// A painting operator read again once the cell its ink needed is drawn
        /// (`inks_readied`), its operands still in its depth's room.
        deferred: ?content.Op = null,
        /// The marked-content sequences its content has begun and not ended (`BMC`,
        /// `BDC`, 14.6), and how many were open once the first of optional content
        /// that isn't shown began: null while what it reads is shown (8.11.3.2).
        marked: u32 = 0,
        hidden_from: ?u32 = null,
    };
}

/// A form's or a glyph's content unpacked, and its stream's dictionary.
pub const Content = struct { bytes: []const u8, dict: Dict };

/// What a stream a page draws is, read once a page however often it's drawn: content
/// (a form's or a Type 3 glyph's), a picture, or anything else, passed over.
const XObject = union(enum) { content: Content, image: xref.Stream, other };

/// The streams a page's walk has read, by object number and the kind it read each as:
/// one stream drawn as two kinds is read for each against that kind's bytes left, so
/// what one kind read never decides another's.
const XObjects = std.AutoHashMapUnmanaged(Kept, XObject);
/// A stream read, by its object number and the kind it was read as.
const Kept = struct { num: u32, kind: Kind };

/// Walks the content `streams`, one after another as one (`page_contents`), with
/// `resources` from state `gs`, forms inside it read in turn on a stack of fixed depth,
/// through `sink`, each glyph's characters put in `collector` when given: all those it
/// placed once it returns, some of them when it fails. Each turn and each byte it reads
/// is paid from `budget` (`turn_work`, `byte_work`): once it can't pay, each content it
/// reads is left as though it ended there. What the walk reads, its XObjects and the
/// room for an operator's operands, lives in `work`, the page's memory.
pub fn walk(
    doc: *Document,
    work: std.mem.Allocator,
    budget: *Budget,
    sink: anytype,
    collector: ?*Collector,
    streams: []const []const u8,
    resources: Dict,
    gs: anytype,
) document.Error!void {
    const WalkFrame = Frame(@TypeOf(gs));
    var frames: [forms_depth_max]WalkFrame = undefined;
    const reader: content.Reader = .init_streams(streams);
    frames[0] = .{
        .reader = reader,
        .resources = resources,
        .source = .page,
        .stream = null,
        .not_page_text = false,
        .uncolored = false,
        .gs = gs,
    };
    if (collector) |counting| counting.bytes_walked += reader.lexer.bytes_left();
    var depth: u32 = 1;
    var xobjects: XObjects = .empty;
    // Each depth's own: a frame's operands, a string being shown, are still read while
    // the glyph descriptions it shows are run in the frames above it
    var operands: [forms_depth_max]content.Operands = @splat(.{ .work = work });
    assert(gs.text.mode <= text_state.mode_invisible_clip);
    const Reading = Walk(@TypeOf(sink));
    var reading: Reading = .{
        .doc = doc,
        .work = work,
        .sink = sink,
        .collector = collector,
        .xobjects = &xobjects,
    };
    // Each turn reads an operator, a byte of the content's or a form's or a glyph's or
    // a cell's at least, or places a glyph, a byte of a string at least, or leaves a
    // frame, entered by one of them; a painting operator is read again at most twice,
    // once for each ink, and a cell its ink needs is left at most twice. A turn not paid
    // for only leaves a frame, or enters a cell again as its leaving asks
    const kinds_most = forms_walked_max + glyphs_walked_max + drawn_walked_max;
    const bytes_most = reader.lexer.bytes_left() + kinds_most + 1;
    const turns_max = 6 * bytes_most;
    var turn: u64 = 0;
    while (turn < turns_max) : (turn += 1) {
        if (depth == 0) break;
        const operands_top = &operands[depth - 1];
        const taken = try turn_taken(WalkFrame, &reading, frames[0..depth], operands_top, budget);
        if (taken.left) depth -= 1;
        assert(depth <= forms_depth_max);
        if (taken.next) |next| {
            assert(depth < forms_depth_max); // As `paid_to_enter` checks
            const into = &frames[depth];
            frame_entered(WalkFrame, &frames[depth - 1], into, next);
            depth += 1;
            try frame_begun(WalkFrame, doc, sink, into, next);
        }
    } else unreachable; // Each operator or glyph a byte, of the content or one it draws
    for (std.enums.values(Kind)) |kind| assert(reading.left.get(kind) <= walked_max(kind));
}

/// What one turn of the walk did: whether it left the top frame, and the frame to enter
/// next, a form or a glyph's description or a cell, from the frame then on top.
const Turn = struct { left: bool, next: ?Next };

/// One turn of the walk on `frames`, paid from `budget` (`turn_work`): a glyph of the
/// top frame's text placed, or its next operator read and done, or, at its end or once
/// the turn can't be paid for, the frame left.
fn turn_taken(
    comptime WalkFrame: type,
    reading: anytype,
    frames: []WalkFrame,
    operands: *content.Operands,
    budget: *Budget,
) document.Error!Turn {
    assert(frames.len > 0);
    const frame = &frames[frames.len - 1];
    const paid = budget.spend(turn_work);
    assert(paid or budget.left == 0); // Once a turn can't be paid, none after can
    if (paid and frame.show != null) {
        return .{ .left = false, .next = try shown_next(WalkFrame, reading, frames) };
    }
    const deferred = frame.deferred;
    frame.deferred = null;
    const next_op = if (paid) deferred orelse
        try operator_paid(&frame.reader, operands, budget) else null;
    const op = next_op orelse {
        return .{ .left = true, .next = try frame_left(WalkFrame, reading, frames) };
    };
    return .{ .left = false, .next = try operate(WalkFrame, reading, frames, op) };
}

/// The next operator `reader` reads, its operands in `operands`, every byte it read for
/// it paid from `budget` (`byte_work`), those read again as its operands' room grew
/// too (content.zig `Reader.bytes_read`): null at the content's end, where it can't be
/// read on, or once the bytes can't be paid for, the content then left as ended.
fn operator_paid(
    reader: *content.Reader,
    operands: *content.Operands,
    budget: *Budget,
) error{OutOfMemory}!?content.Op {
    const before = reader.bytes_read;
    const op = try reader.next(operands);
    assert(reader.bytes_read >= before);
    const paid = budget.spend((reader.bytes_read - before) * byte_work);
    assert(paid or budget.left == 0);
    return if (paid) op else null;
}

/// The top frame of `frames`, read to its end, left: a form's or a glyph's or a cell's
/// state saved as it was entered put back (`frame_ended`); for a pattern's cell, the
/// frame of the cell the sink hands back to be run again, to be entered next, from the
/// frame under it.
fn frame_left(
    comptime WalkFrame: type,
    reading: anytype,
    frames: []WalkFrame,
) document.Error!?Next {
    assert(frames.len > 0);
    const frame = &frames[frames.len - 1];
    if (frame.source == .page) return null;
    try frame_ended(WalkFrame, reading.sink, frame);
    assert(frames.len > 1); // Entered from the frame under it
    const under = &frames[frames.len - 2].gs;
    switch (frame.source) {
        .form => if (frame.group) try reading.sink.group_ended(under),
        .mask => try reading.sink.mask_ended(under),
        .pattern => {
            const again = try reading.sink.cell_ended() orelse return null;
            return cell_next(WalkFrame, reading, frames[0 .. frames.len - 1], again);
        },
        .glyph => {},
        .page => unreachable, // Left above
    }
    return null;
}

/// Frame `into`, just entered to read `next`, begun as the sink draws it: a cell begun
/// in its own state, the state saved as it's begun, a form, a cell or a mask's group
/// clipped to its box, and a mask's group or a transparency group then begun as one.
fn frame_begun(
    comptime WalkFrame: type,
    doc: *Document,
    sink: anytype,
    into: *WalkFrame,
    next: Next,
) document.Error!void {
    assert(into.source == next.source);
    assert(into.stream == next.num);
    if (next.source == .pattern) try sink.cell_begun(&into.gs);
    try sink.command(&into.gs, into.resources, .save);
    switch (next.source) {
        .form, .pattern, .mask => {
            try box_clipped(WalkFrame, doc, sink, into, next.content.dict);
        },
        .glyph => {}, // A glyph's description is clipped by nothing of its own
        .page => unreachable, // Entered only from the page
    }
    switch (next.source) {
        .form => if (next.group) |group| try sink.group_begun(&into.gs, group),
        .mask => try sink.mask_begun(&into.gs),
        .glyph, .pattern => {},
        .page => unreachable, // Entered only from the page
    }
}

/// A form's or a pattern cell's `frame` clipped to its `/BBox` (8.10.1, 8.7.3.2), in
/// its own space: the rectangle a path, clipped to and ended with `n`, as its content
/// would ask. Nothing for a box that isn't four numbers.
fn box_clipped(
    comptime WalkFrame: type,
    doc: *Document,
    sink: anytype,
    frame: *WalkFrame,
    dict: Dict,
) document.Error!void {
    assert(frame.source != .page);
    assert(frame.source != .glyph);
    const box = try doc.deref(dict.get("BBox") orelse return);
    if (box != .array or box.array.len != 4) return;
    var corners: [4]f32 = undefined;
    for (box.array, &corners) |item, *corner| {
        corner.* = @floatCast((try doc.deref(item)).number() orelse return);
    }
    const rectangle: Rectangle = .{
        .x = @min(corners[0], corners[2]),
        .y = @min(corners[1], corners[3]),
        .width = @abs(corners[2] - corners[0]),
        .height = @abs(corners[3] - corners[1]),
    };
    assert(!(rectangle.width < 0));
    try sink.command(&frame.gs, frame.resources, .{ .rectangle = rectangle });
    const ended = painting_of(.n, .nonzero);
    try sink.command(&frame.gs, frame.resources, .{ .painting = ended });
}

/// The form or glyph frame `frame` read to its end: the state saved as it was entered
/// put back, and each its content saved and didn't put back.
fn frame_ended(comptime WalkFrame: type, sink: anytype, frame: *WalkFrame) document.Error!void {
    assert(frame.source != .page);
    assert(frame.stream != null);
    const unrestored = @min(frame.depth, saved_max);
    for (0..unrestored + 1) |_| try sink.command(&frame.gs, frame.resources, .restore);
}

/// The content read next, a form's, a Type 3 glyph's or a pattern's cell: by its
/// object's number, which no frame under it may be reading, with the space it's drawn
/// in and its resources.
const Next = struct {
    num: u32,
    source: Source,
    content: Content,
    /// Its space to the user space of the frame that draws it: a form's matrix, or a
    /// glyph's matrix on to where it's placed; a cell's to the device, whatever draws it.
    transform: Matrix,
    resources: Dict,
    /// An uncoloured cell's: a shape, its own colours ignored.
    uncolored: bool = false,
    /// A form's `/Group` dictionary, when it's a transparency group (11.6.6).
    group: ?Dict = null,
};

/// What a walk reads its operators with, beside the frames it reads them from.
fn Walk(comptime SinkPointer: type) type {
    // The sink handed by pointer, as what it's handed changes it: fonts read, pages drawn
    comptime assert(@typeInfo(SinkPointer).pointer.size == .one);
    comptime assert(!@typeInfo(SinkPointer).pointer.attrs.@"const");
    return struct {
        doc: *Document,
        work: std.mem.Allocator,
        sink: SinkPointer,
        collector: ?*Collector,
        xobjects: *XObjects,
        /// The bytes of each kind of content the walk may still read (`walked_max`).
        left: std.EnumArray(Kind, u64) = .init(.{
            .forms = forms_walked_max,
            .glyphs = glyphs_walked_max,
            .drawn = drawn_walked_max,
        }),
        /// Which optional content groups the document shows, read the first time content
        /// names one.
        groups: ?optional.Groups = null,
    };
}

/// Every operator by the part of the walk that reads it, each in exactly one group
/// (content.group_of, which checks so as it's compiled): the walk switches once on the
/// group, and each part on its own operators, whole.
const Group = union(enum) {
    state: enum { q, Q, cm },
    font: enum { Tf },
    text_setting: text_state.Setting,
    text_showing: text_state.Showing,
    xobject: enum { Do },
    /// A graphics state parameter dictionary set (8.4.5), which may hold a soft mask.
    graphics_state: enum { gs },
    path: Path,
    /// The clipping path operators (8.5.4).
    clip: enum { W, @"W*" },
    painting: Paints,
    line: Line,
    color: Colors,
    color_space: enum { cs, CS },
    inline_image: enum { BI },
    text_end: enum { ET },
    /// Marked content (14.6), which may be optional content's (8.11.3.2).
    marked: enum { BMC, BDC, EMC },
    /// A Type 3 glyph's width and whether it's coloured (9.6.5).
    glyph_width: enum { d0, d1 },
    shading: enum { sh },
    // Marked points, compatibility sections, rendering intents and flatness say nothing
    // of where things are drawn; `ID` and `EI` come inside `BI`'s operator; and a word no
    // PDF names is a later PDF's: all passed over
    passed: enum { MP, DP, BX, EX, ri, i, ID, EI, unknown },
};

/// The path operators (8.5.2).
const Path = enum { m, l, c, v, y, re, h };
/// The painting operators (8.5.3).
const Paints = enum { b, B, @"b*", @"B*", f, F, @"f*", S, s, n };
/// The line's state (8.4.3).
const Line = enum { w, J, j, M, d };
/// The colour operators (8.6.8) but those setting a space.
const Colors = enum { g, G, rg, RG, k, K, sc, SC, scn, SCN };

/// One operator of the top frame of `frames`, read by `reading` (a `*Walk`): the state
/// this reads, the text-showing one begun, its glyphs placed in the turns after, the
/// sink's command for what's drawn; the frame of the form a `Do` names, to be read next.
fn operate(
    comptime WalkFrame: type,
    reading: anytype,
    frames: []WalkFrame,
    op: content.Op,
) document.Error!?Next {
    assert(frames.len > 0);
    assert(op.operands.len <= content.operands_max);
    const frame = &frames[frames.len - 1];
    const operands = op.operands;
    const sink = reading.sink;
    switch (content.group_of(Group, op.operator)) {
        .state => |state| switch (state) {
            .q => if (save(WalkFrame, frame)) try hand(WalkFrame, sink, frame, .save),
            .Q => if (restore(WalkFrame, frame)) try hand(WalkFrame, sink, frame, .restore),
            .cm => if (Matrix.of(operands)) |transform| {
                frame.gs.ctm = transform.then(frame.gs.ctm);
                frame.gs.page_ctm = transform.then(frame.gs.page_ctm);
            },
        },
        .font => if (operands.len == 2) try set_font(WalkFrame, reading, frame, operands),
        .text_setting => |setting| frame.machine.apply(&frame.gs.text, setting, operands),
        .text_showing => |showing| {
            if (try inks_readied(WalkFrame, reading, frames, op)) |cell| return cell;
            frame.show = frame.machine.show_begin(&frame.gs.text, showing, operands);
        },
        .xobject => return xobject(WalkFrame, reading, frames, op),
        .graphics_state => return graphics_state(WalkFrame, reading, frames, operands),
        .path => |path| if (path_command(path, operands)) |command| {
            try hand(WalkFrame, sink, frame, command);
        },
        .clip => |clip| frame.clip = if (clip == .W) .nonzero else .even_odd,
        .painting => |painting| {
            if (try inks_readied(WalkFrame, reading, frames, op)) |cell| return cell;
            try path_painted(WalkFrame, sink, frame, painting);
        },
        .line => |line| if (line_command(line, operands)) |command| {
            try hand(WalkFrame, sink, frame, command);
        },
        // An uncoloured glyph's colour is the one it's shown in: its own ignored (9.6.5)
        .color => |color| if (!frame.uncolored) {
            try sink.color(&frame.gs, frame.resources, color_of(color, operands));
        },
        .color_space => |space| if (operands.len == 1 and !frame.uncolored) {
            const target: Target = switch (space) {
                .cs => .fill,
                .CS => .stroke,
            };
            const set: Command = .{ .color_space = .{ .target = target, .name = operands[0] } };
            try hand(WalkFrame, sink, frame, set);
        },
        .inline_image => if (op.inline_image) |image| {
            return inline_image(WalkFrame, reading, frames, op, image);
        },
        .text_end => try hand(WalkFrame, sink, frame, .text_end),
        .marked => |marked| try mark(WalkFrame, reading, frame, marked, operands),
        // `d1` begins an uncoloured glyph's description; anywhere else it says nothing
        .glyph_width => |width| if (width == .d1 and frame.source == .glyph) {
            frame.uncolored = true;
        },
        .shading => if (operands.len == 1) {
            try hand(WalkFrame, sink, frame, .{ .shading = operands[0] });
        },
        .passed => {},
    }
    return null;
}

/// The painting operator `painting` (8.5.3) ending the path `frame`'s content built,
/// handed with the clip `W` or `W*` asked of that path, which ends with it (8.5.4).
fn path_painted(
    comptime WalkFrame: type,
    sink: anytype,
    frame: *WalkFrame,
    painting: Paints,
) document.Error!void {
    const ended = painting_of(painting, frame.clip);
    assert(std.meta.eql(ended.clip, frame.clip));
    frame.clip = null;
    try hand(WalkFrame, sink, frame, .{ .painting = ended });
    assert(frame.clip == null); // Handing paints, never sets a clip
}

/// The next glyph the top frame of `frames` shows, placed by its text object: its
/// characters collected, but for a glyph drawn inside a glyph, whose text is that
/// glyph's drawing, and handed to the sink; the frame of the Type 3 glyph description
/// the sink hands back, to be run next. The showing ends once it has placed them all.
fn shown_next(
    comptime WalkFrame: type,
    reading: anytype,
    frames: []WalkFrame,
) document.Error!?Next {
    const frame = &frames[frames.len - 1];
    assert(frame.show != null);
    assert(frame.gs.text.mode <= text_state.mode_invisible_clip);
    const placed = frame.machine.show_next(frame.gs.text, &frame.show.?) orelse {
        frame.show = null;
        return null;
    };
    // Optional content not shown: its text moves the text on, but no reader sees it, so
    // it's neither drawn nor read as the page's (8.11.3.2)
    if (frame.hidden_from != null) return null;
    if (!frame.not_page_text) {
        if (reading.collector) |collector| try collector.add(placed, frame.gs.page_ctm);
    }
    const description = try reading.sink.glyph(&frame.gs, placed) orelse return null;
    const ref = description.ref;
    const read = try stream_read(reading, ref, .content, .glyphs) orelse return null;
    if (read != .content) return null; // A picture's stream, as a form names it
    const left = reading.left.getPtr(.glyphs);
    if (!paid_to_enter(WalkFrame, frames, ref.num, read.content, left)) return null;
    return .{
        .num = ref.num,
        .source = .glyph,
        .content = read.content,
        .transform = description.matrix.then(placed.at),
        .resources = description.resources orelse frame.resources,
    };
}

/// `Tf`: the font its name gives and its size, the sink's font and its text's together.
fn set_font(
    comptime WalkFrame: type,
    reading: anytype,
    frame: *WalkFrame,
    operands: []const Object,
) document.Error!void {
    assert(operands.len == 2);
    const named = try font_named(reading.doc, frame.resources, operands[0]);
    try font_chosen(WalkFrame, reading, frame, named, operands[1].number() orelse 0);
}

/// The text font (9.3.1) `font`, a font dictionary or a reference to one (null for
/// none), set at `size`: by `Tf`, or by a graphics state's `/Font` (8.4.5).
fn font_chosen(
    comptime WalkFrame: type,
    reading: anytype,
    frame: *WalkFrame,
    font: ?Object,
    size: f64,
) document.Error!void {
    frame.gs.font = if (font) |given| try reading.sink.font(given) else null;
    frame.gs.text.font = if (frame.gs.font) |set| &set.text else null;
    frame.gs.text.size = @floatCast(size);
    assert((frame.gs.font == null) == (frame.gs.text.font == null));
    if (font == null) assert(frame.gs.font == null);
}

/// `Do` with its `operands`: a picture handed to the sink, or the frame of the form it
/// names, read once a page; null for anything else, or a form `paid_to_enter` refuses.
fn xobject(
    comptime WalkFrame: type,
    reading: anytype,
    frames: []WalkFrame,
    op: content.Op,
) document.Error!?Next {
    assert(frames.len <= forms_depth_max);
    assert(reading.left.get(.forms) <= forms_walked_max);
    const frame = &frames[frames.len - 1];
    const ref = try xobject_named(reading.doc, frame.resources, op.operands) orelse return null;
    const read = try stream_read(reading, ref, .xobject, .forms) orelse return null;
    switch (read) {
        .image => |image| if (try shown(reading, frame, image.dict.get("OC"))) {
            // An image mask paints in the fill (8.9.6.2); any other picture in its own
            if (try stencil(reading.doc, image.dict)) {
                if (try inks_readied(WalkFrame, reading, frames, op)) |cell| return cell;
            }
            try hand(WalkFrame, reading.sink, frame, .{ .image = image });
        },
        .content => |form| {
            if (!try shown(reading, frame, form.dict.get("OC"))) return null; // Nothing seen
            const left = reading.left.getPtr(.forms);
            if (!paid_to_enter(WalkFrame, frames, ref.num, form, left)) return null;
            if (reading.collector) |counting| counting.bytes_walked += form.bytes.len;
            return try form_next(reading.doc, frame.resources, ref.num, form);
        },
        .other => {},
    }
    return null;
}

/// The inks the painting operator `op` of the top frame of `frames` paints in made
/// ready by the sink before it paints: the frame of the cell a tiling pattern's tile
/// needs drawn first, `op` read again once it's drawn; null when they're ready, as
/// they are where nothing's shown (8.11.3.2), and once they're made the sink has them
/// ready. A cell that can't be entered (`cell_next`) is never drawn, and the sink is
/// asked for the next ink's: `op` is read again only for a cell entered, so it runs once.
fn inks_readied(
    comptime WalkFrame: type,
    reading: anytype,
    frames: []WalkFrame,
    op: content.Op,
) document.Error!?Next {
    assert(frames.len > 0);
    const frame = &frames[frames.len - 1];
    assert(frame.deferred == null); // Taken as it's read again
    if (frame.hidden_from != null) return null; // Nothing painted
    // Each ink made ready once, its cell entered or refused: then none is left
    for (0..inks_painted_max + 1) |_| {
        const cell = try reading.sink.ink_ready(&frame.gs) orelse return null;
        const next = try cell_next(WalkFrame, reading, frames, cell) orelse continue;
        frame.deferred = op;
        return next;
    }
    unreachable; // The sink hands back a cell for each ink at most
}

/// The inks a painting operator paints in at most: its fill and its stroke (8.5.3).
const inks_painted_max = 2;

/// An inline picture handed to the sink, `op` its operator: an image mask (8.9.6.2,
/// its key abbreviated, 8.9.7) painted in the fill once the fill's ink is ready.
fn inline_image(
    comptime WalkFrame: type,
    reading: anytype,
    frames: []WalkFrame,
    op: content.Op,
    image: content.Inline,
) document.Error!?Next {
    assert(frames.len > 0);
    assert(op.inline_image != null);
    const frame = &frames[frames.len - 1];
    const mask = image.dict.get("ImageMask") orelse image.dict.get("IM") orelse .null;
    if (mask == .boolean and mask.boolean) {
        if (try inks_readied(WalkFrame, reading, frames, op)) |cell| return cell;
    }
    try hand(WalkFrame, reading.sink, frame, .{ .inline_image = image });
    return null;
}

/// Whether a picture's dictionary `dict` says it's an image mask (8.9.6.2), painted in
/// the fill.
fn stencil(doc: *Document, dict: Dict) error{OutOfMemory}!bool {
    const given = try doc.deref(dict.get("ImageMask") orelse return false);
    return given == .boolean and given.boolean;
}

/// `command` handed to the sink by `frame`, as optional content that isn't shown has it
/// (8.11.3.2): the state set and paths made and clipped by as shown content does, but
/// nothing painted.
fn hand(
    comptime WalkFrame: type,
    sink: anytype,
    frame: *WalkFrame,
    command: Command,
) document.Error!void {
    if (frame.hidden_from) |from| assert(from <= frame.marked);
    const handed = if (frame.hidden_from == null) command else unpainted(command) orelse return;
    assert(std.meta.activeTag(handed) == std.meta.activeTag(command));
    try sink.command(&frame.gs, frame.resources, handed);
}

/// What `command` does in optional content that isn't shown (8.11.3.2): all it does in
/// content that is but paint. A painting ends its path, clipping as it asks, as `n`
/// does; a picture isn't drawn.
fn unpainted(command: Command) ?Command {
    return switch (command) {
        .move_to, .line_to, .curve_to, .rectangle, .close => command,
        .line_width, .line_cap, .line_join, .miter_limit, .dash => command,
        .color_space, .text_end, .save, .restore => command,
        .painting => |painting| .{ .painting = painting_of(.n, painting.clip) },
        .image, .inline_image, .shading => null,
    };
}

/// A marked-content operator (14.6) with its `operands`: a sequence begun or ended in
/// `frame`, one of optional content that isn't shown (8.11.3.2) hiding what it reads
/// until it ends, those inside it with it. An `EMC` with none begun ends nothing.
fn mark(
    comptime WalkFrame: type,
    reading: anytype,
    frame: *WalkFrame,
    marked: @FieldType(Group, "marked"),
    operands: []const Object,
) document.Error!void {
    assert(operands.len <= content.operands_max);
    switch (marked) {
        .BMC => frame.marked += 1,
        .BDC => {
            frame.marked += 1;
            // Inside content not shown already, all it marks is hidden with it
            if (frame.hidden_from == null) {
                const entry = try optional_entry(reading.doc, frame.resources, operands);
                if (!try shown(reading, frame, entry)) frame.hidden_from = frame.marked;
            }
        },
        .EMC => if (frame.marked > 0) {
            if (frame.hidden_from == frame.marked) frame.hidden_from = null;
            frame.marked -= 1;
        },
    }
    if (frame.hidden_from) |from| assert(from <= frame.marked);
}

/// The optional content `BDC`'s `operands` mark their sequence as (8.11.3.2): a group
/// or membership dictionary named in the resources' `/Properties`, or given in place;
/// null for a sequence of another tag, or one naming none.
// Assertions: it reads the content's operands and the file's names, whatever they are.
fn optional_entry(
    doc: *Document,
    resources: Dict,
    operands: []const Object,
) error{OutOfMemory}!?Object {
    if (operands.len != 2) return null;
    const tag = operands[0].as_name() orelse return null;
    if (!std.mem.eql(u8, tag, "OC")) return null;
    const name = operands[1].as_name() orelse return operands[1];
    const properties = try doc.dict_of(resources.get("Properties")) orelse return null;
    return properties.get(name);
}

/// Whether what `frame` draws with optional content `entry` (null for none) is shown:
/// it's inside none that isn't, and `entry` names none that isn't (8.11.2). The
/// document's groups are read the first time content names one.
fn shown(reading: anytype, frame: anytype, entry: ?Object) document.Error!bool {
    if (frame.hidden_from) |from| assert(from <= frame.marked);
    if (frame.hidden_from != null) return false;
    const named = entry orelse return true;
    if (reading.groups == null) {
        reading.groups = try optional.Groups.read(reading.doc, reading.work);
    }
    const groups = &reading.groups.?;
    groups.invariants();
    return groups.shown(reading.doc, named);
}

/// The frame of `cell`, handed back by the sink for the top frame of `frames`, its
/// content charged to the cells' and masks' bytes on each run; null for one
/// `paid_to_enter` refuses, inside itself, too deep or too long, which the sink never
/// begins.
fn cell_next(
    comptime WalkFrame: type,
    reading: anytype,
    frames: []WalkFrame,
    cell: Cell,
) document.Error!?Next {
    assert(frames.len > 0);
    assert(reading.left.get(.drawn) <= drawn_walked_max);
    const frame = &frames[frames.len - 1];
    const num = cell.ref.num;
    const left = reading.left.getPtr(.drawn);
    if (!paid_to_enter(WalkFrame, frames, num, cell.content, left)) return null;
    return .{
        .num = num,
        .source = .pattern,
        .content = cell.content,
        .transform = cell.matrix,
        .resources = cell.resources orelse frame.resources,
        .uncolored = cell.uncolored,
    };
}

/// How a stream is read the first time it's drawn: as an XObject `Do` names, by its
/// subtype, or as a Type 3 glyph's description, content whatever it says.
const ReadAs = enum { xobject, content };

/// Stream `ref`, as `reading` (a `*Walk`) has it, read once a page as `as` reads it for
/// `kind`, content unpacked to the bytes of `kind` the walk may still read at most.
fn stream_read(
    reading: anytype,
    ref: object.Ref,
    as: ReadAs,
    kind: Kind,
) error{OutOfMemory}!?XObject {
    const left = reading.left.get(kind);
    assert(left <= walked_max(kind));
    const key: Kept = .{ .num = ref.num, .kind = kind };
    const found = try reading.xobjects.getOrPut(reading.work, key);
    if (!found.found_existing) {
        // Nothing until it's read, so memory running out leaves none half read
        found.value_ptr.* = .other;
        const doc = reading.doc;
        found.value_ptr.* = switch (as) {
            .xobject => try xobject_read(doc, reading.work, ref, left),
            .content => try content_read(doc, reading.work, ref, left),
        };
    }
    assert(reading.xobjects.contains(key));
    return found.value_ptr.*;
}

/// Whether content `num` may be drawn from the top frame of `frames`, and if so its
/// bytes paid from `left`, what the page's walk may still read of its kind: not one too
/// deep, one already being read in `frames`, which would draw itself without end, or
/// one longer than the bytes left (`walked_max`).
fn paid_to_enter(
    comptime WalkFrame: type,
    frames: []const WalkFrame,
    num: u32,
    read: Content,
    left: *u64,
) bool {
    assert(frames.len > 0);
    assert(left.* <= kinds_walked_most);
    if (frames.len == forms_depth_max) return false; // Too deep: passed over
    for (frames) |under| {
        if (under.stream == num) return false; // Inside itself
    }
    if (read.bytes.len > left.*) return false;
    left.* -= read.bytes.len;
    return true;
}

/// `q`: the graphics state saved, past the most saved counted all the same, so each
/// `Q` matches its `q`. Whether it was saved.
fn save(comptime WalkFrame: type, frame: *WalkFrame) bool {
    const saved = frame.depth < saved_max;
    if (saved) frame.saved[frame.depth] = frame.gs;
    frame.depth += 1;
    assert(frame.depth > 0);
    return saved;
}

/// `Q`: the graphics state its `q` saved put back; a `Q` with no `q` before it does
/// nothing. Whether a state was put back, as its `q` saved one.
fn restore(comptime WalkFrame: type, frame: *WalkFrame) bool {
    if (frame.depth == 0) return false;
    frame.depth -= 1;
    const saved = frame.depth < saved_max;
    if (saved) frame.gs = frame.saved[frame.depth];
    return saved;
}

/// The XObject `Do`'s one operand names in `resources`, by reference: null for none,
/// or one given in place, which no stream can be.
// Assertions: it looks up the file's own names, whatever they hold.
fn xobject_named(
    doc: *Document,
    resources: Dict,
    operands: []const Object,
) error{OutOfMemory}!?object.Ref {
    if (operands.len != 1) return null;
    const name = operands[0].as_name() orelse return null;
    const xobjects = try doc.dict_of(resources.get("XObject")) orelse return null;
    const ref = xobjects.get(name) orelse return null;
    if (ref != .ref) return null;
    return ref.ref;
}

/// XObject `ref` read into `work` once a page: a picture's stream, kept to be decoded
/// as it's drawn, a form's content (`content_read`), or another kind.
// Assertions: it reads the file's own dictionary; `content_read` checks what it unpacks.
fn xobject_read(
    doc: *Document,
    work: std.mem.Allocator,
    ref: object.Ref,
    left: u64,
) error{OutOfMemory}!XObject {
    const stream = try doc.stream(work, ref) orelse return .other;
    const subtype_given = stream.dict.get("Subtype") orelse return .other;
    const subtype = subtype_given.as_name() orelse return .other;
    if (std.mem.eql(u8, subtype, "Image")) return .{ .image = stream };
    if (!std.mem.eql(u8, subtype, "Form")) return .other;
    return content_read(doc, work, ref, left);
}

/// Content stream `ref`, a form's or a Type 3 glyph's, unpacked into `work` once a page;
/// another kind for one that can't be read. Unpacked to `left` bytes at most, what the
/// page's walk may still read of its kind: one longer couldn't be drawn, so its
/// unpacking would only take the page's memory.
fn content_read(
    doc: *Document,
    work: std.mem.Allocator,
    ref: object.Ref,
    left: u64,
) error{OutOfMemory}!XObject {
    assert(left <= kinds_walked_most);
    if (left == 0) return .other; // No content can be drawn any more
    const size_max: u32 = @intCast(@min(content_size_max, left));
    assert(size_max > 0); // Some of its kind left to read
    const read = try content_of(doc, work, ref, size_max) orelse return .other;
    return .{ .content = read };
}

/// Content stream `ref` unpacked into `alloc`, to `size_max` bytes at most: null for one
/// that can't be read, is damaged, or is longer.
pub fn content_of(
    doc: *Document,
    alloc: std.mem.Allocator,
    ref: object.Ref,
    size_max: u32,
) error{OutOfMemory}!?Content {
    assert(size_max > 0);
    assert(size_max <= content_size_max);
    // Damaged, longer than can be drawn, or a picture codec's: no content
    const unpacked = try doc.stream_bytes(alloc, ref, size_max) orelse return null;
    return .{ .bytes = unpacked.bytes, .dict = unpacked.dict };
}

/// Form `num`, its content `form`, read next from a frame of `resources`: through its
/// matrix, with its own resources, else those, a transparency group when its `/Group`
/// says so (8.10.3, 11.6.6).
fn form_next(
    doc: *Document,
    resources: Dict,
    num: u32,
    form: Content,
) error{OutOfMemory}!Next {
    assert(form.bytes.len <= content_size_max);
    var transform: Matrix = .{};
    if (form.dict.get("Matrix")) |given| {
        const value = try doc.deref(given);
        const read: ?Matrix = if (value == .array) Matrix.of(value.array) else null;
        if (read) |form_matrix| transform = form_matrix;
    }
    const next: Next = .{
        .num = num,
        .source = .form,
        .content = form,
        .transform = transform,
        .resources = try doc.dict_of(form.dict.get("Resources")) orelse resources,
        .group = try transparency_group(doc, form.dict),
    };
    assert(next.content.bytes.len == form.bytes.len);
    return next;
}

/// A form's `/Group` dictionary when it's a transparency group, its `/S` naming
/// `Transparency` (8.10.3, table 96): null for none, or a group of another kind.
fn transparency_group(doc: *Document, dict: Dict) error{OutOfMemory}!?Dict {
    const group = try doc.dict_of(dict.get("Group")) orelse return null;
    const kind = try doc.deref(group.get("S") orelse return null);
    const name = kind.as_name() orelse return null;
    return if (std.mem.eql(u8, name, "Transparency")) group else null;
}

/// `gs` with its `operands` (8.4.5): the graphics state parameter dictionary the
/// resources name so, its font (`/Font`) set here, as `Tf` sets one, and the rest by
/// the sink, and the frame of the soft mask's group it hands back, to be read next;
/// null for none.
fn graphics_state(
    comptime WalkFrame: type,
    reading: anytype,
    frames: []WalkFrame,
    operands: []const Object,
) document.Error!?Next {
    assert(frames.len > 0);
    assert(operands.len <= content.operands_max);
    if (operands.len != 1) return null;
    const name = operands[0].as_name() orelse return null;
    const frame = &frames[frames.len - 1];
    const doc = reading.doc;
    const states = try doc.dict_of(frame.resources.get("ExtGState")) orelse return null;
    const parameters = try doc.dict_of(states.get(name)) orelse return null;
    try state_font_set(WalkFrame, reading, frame, parameters);
    const mask = try reading.sink.graphics_state(&frame.gs, parameters) orelse return null;
    return mask_next(WalkFrame, reading, frames, mask);
}

/// A graphics state parameter dictionary's font, `/Font [font size]` (8.4.5, table
/// 58): the font and its size set as `Tf` sets them. Nothing for an entry that isn't
/// a font and a number.
// Assertions: it reads the file's own dictionary; `font_chosen` asserts what it sets.
fn state_font_set(
    comptime WalkFrame: type,
    reading: anytype,
    frame: *WalkFrame,
    parameters: Dict,
) document.Error!void {
    const doc = reading.doc;
    const given = try doc.deref(parameters.get("Font") orelse return);
    if (given != .array or given.array.len != 2) return;
    const size = (try doc.deref(given.array[1])).number() orelse return;
    try font_chosen(WalkFrame, reading, frame, given.array[0], size);
}

/// The frame of the soft mask group form `ref` (11.6.5.2), handed back by the sink for
/// `gs` in the top frame of `frames`: read as a form `Do` names is, its content charged
/// to the cells' and masks' bytes; null for a stream that isn't a form, or one
/// `paid_to_enter` refuses.
fn mask_next(
    comptime WalkFrame: type,
    reading: anytype,
    frames: []WalkFrame,
    ref: object.Ref,
) document.Error!?Next {
    assert(frames.len > 0);
    assert(reading.left.get(.drawn) <= drawn_walked_max);
    const frame = &frames[frames.len - 1];
    const read = try stream_read(reading, ref, .xobject, .drawn) orelse return null;
    if (read != .content) return null; // A picture, or no stream
    const left = reading.left.getPtr(.drawn);
    if (!paid_to_enter(WalkFrame, frames, ref.num, read.content, left)) return null;
    var next = try form_next(reading.doc, frame.resources, ref.num, read.content);
    // A mask's group is begun as the mask, never as a group painted
    next.source = .mask;
    next.group = null;
    return next;
}

/// Content `next` as a frame, made in `into`, drawn from the state of `frame`, which
/// draws it: a form, a glyph or a soft mask's group through its transform; a cell in a
/// state of its own, begun in its space, whose paint the sink sets (`cell_begun`). Inside
/// a glyph, a cell or a mask's group when `frame` is or it is one.
fn frame_entered(
    comptime WalkFrame: type,
    frame: *const WalkFrame,
    into: *WalkFrame,
    next: Next,
) void {
    assert(frame.stream != next.num); // Never inside itself, as `paid_to_enter` checks
    assert(frame != into);
    var gs = frame.gs;
    switch (next.source) {
        .form, .glyph, .mask => {
            gs.ctm = next.transform.then(gs.ctm);
            gs.page_ctm = next.transform.then(gs.page_ctm);
            gs.stream_space = gs.page_ctm; // Its own space, where its patterns are placed
        },
        // Its own space is its pattern's, the device's through its transform
        .pattern => gs = .{ .ctm = next.transform, .paint = frame.gs.paint },
        .page => unreachable, // Entered only from the page
    }
    into.* = .{
        .reader = .init(next.content.bytes),
        .resources = next.resources,
        .source = next.source,
        .stream = next.num,
        .not_page_text = frame.not_page_text or next.source != .form,
        .uncolored = frame.uncolored or next.uncolored,
        .group = next.group != null,
        .gs = gs,
    };
}

/// The path operators (8.5.2), their `operands` read: null for one with the wrong count.
// Assertions: a reading of the content's operands, any of which may be anything.
fn path_command(operator: Path, operands: []const Object) ?Command {
    assert(operands.len <= content.operands_max);
    return switch (operator) {
        .m => if (operands.len == 2) .{ .move_to = point(operands[0], operands[1]) } else null,
        .l => if (operands.len == 2) .{ .line_to = point(operands[0], operands[1]) } else null,
        .c => if (operands.len == 6) .{ .curve_to = .{
            .control_first = point(operands[0], operands[1]),
            .control_second = point(operands[2], operands[3]),
            .to = point(operands[4], operands[5]),
        } } else null,
        .v => if (operands.len == 4) .{ .curve_to = .{
            .control_first = null,
            .control_second = point(operands[0], operands[1]),
            .to = point(operands[2], operands[3]),
        } } else null,
        .y => if (operands.len == 4) .{ .curve_to = .{
            .control_first = point(operands[0], operands[1]),
            .control_second = point(operands[2], operands[3]),
            .to = point(operands[2], operands[3]),
        } } else null,
        .re => if (operands.len == 4) .{ .rectangle = .{
            .x = number_or(operands[0], 0),
            .y = number_or(operands[1], 0),
            .width = number_or(operands[2], 0),
            .height = number_or(operands[3], 0),
        } } else null,
        .h => .close,
    };
}

/// What a painting operator (8.5.3) does with the path, then clipping to it by `clip`,
/// the rule `W` or `W*` asked of it (8.5.4), or not.
fn painting_of(operator: Paints, clip: ?Rule) Painting {
    const painting: Painting = switch (operator) {
        .f, .F => .{ .close = false, .fill = .nonzero, .stroke = false, .clip = clip },
        .@"f*" => .{ .close = false, .fill = .even_odd, .stroke = false, .clip = clip },
        .S => .{ .close = false, .fill = null, .stroke = true, .clip = clip },
        .s => .{ .close = true, .fill = null, .stroke = true, .clip = clip },
        .B => .{ .close = false, .fill = .nonzero, .stroke = true, .clip = clip },
        .@"B*" => .{ .close = false, .fill = .even_odd, .stroke = true, .clip = clip },
        .b => .{ .close = true, .fill = .nonzero, .stroke = true, .clip = clip },
        .@"b*" => .{ .close = true, .fill = .even_odd, .stroke = true, .clip = clip },
        .n => .{ .close = false, .fill = null, .stroke = false, .clip = clip },
    };
    // Closing matters only to a stroke: a fill closes every subpath anyway
    if (painting.close) assert(painting.stroke);
    // Only `n` paints nothing
    if (painting.fill == null and !painting.stroke) assert(operator == .n);
    return painting;
}

/// The line's state (8.4.3), its operators' `operands` read: null for one with the
/// wrong count.
// Assertions: a reading of the content's operands, any of which may be anything.
fn line_command(operator: Line, operands: []const Object) ?Command {
    assert(operands.len <= content.operands_max);
    return switch (operator) {
        .w => if (operands.len == 1) .{
            .line_width = @max(number_or(operands[0], line_width_default), 0),
        } else null,
        .J => if (operands.len == 1) .{
            .line_cap = .of(operands[0].number() orelse 0),
        } else null,
        .j => if (operands.len == 1) .{
            .line_join = .of(operands[0].number() orelse 0),
        } else null,
        .M => if (operands.len == 1) .{
            .miter_limit = number_or(operands[0], miter_limit_default),
        } else null,
        .d => if (operands.len == 2) .{ .dash = .of(operands[0], operands[1]) } else null,
    };
}

/// The colour operators setting a colour (8.6.8), their `operands` the components.
// Assertions: a reading of the content's operands, any of which may be anything.
fn color_of(operator: Colors, operands: []const Object) Color {
    assert(operands.len <= content.operands_max);
    const target: Target = switch (operator) {
        .g, .rg, .k, .sc, .scn => .fill,
        .G, .RG, .K, .SC, .SCN => .stroke,
    };
    const space: ?DeviceSpace = switch (operator) {
        .g, .G => .gray,
        .rg, .RG => .rgb,
        .k, .K => .cmyk,
        .sc, .SC, .scn, .SCN => null,
    };
    return .{ .target = target, .space = space, .components = operands };
}

/// The point two operands give, each 0 when it isn't a number.
fn point(x: Object, y: Object) Point {
    return .{ .x = number_or(x, 0), .y = number_or(y, 0) };
}

/// An operand's number, `otherwise` when it isn't one.
fn number_or(operand: Object, otherwise: f64) f32 {
    return @floatCast(operand.number() orelse otherwise);
}

/// How a page's resources name a font, as a sink keeps the fonts it reads by: a
/// reference, or the address of the dictionary given in place, which the document or
/// the page reads once, so each `Tf` naming it finds it at the same address.
pub const FontName = union(enum) {
    ref: u32,
    dict: usize, // usize: an address

    /// How `named`, as the resources give it, names a font; null for anything else.
    // Assertions: it reads the file's own object, whatever it holds.
    pub fn of(named: Object) ?FontName {
        const name: FontName = switch (named) {
            .ref => |reference| .{ .ref = reference.num },
            .dict => |dict| .{ .dict = @intFromPtr(dict.entries.ptr) },
            .null, .boolean, .integer, .real, .name, .string, .array => return null, // No font
        };
        assert(name != .dict or name.dict != 0);
        return name;
    }
};

/// The font `name` names in `resources`, as they give it: a reference or the font's
/// dictionary itself. Null for none, or for a name that isn't one.
fn font_named(doc: *Document, resources: Dict, name: Object) error{OutOfMemory}!?Object {
    const key = name.as_name() orelse return null;
    const fonts = try doc.dict_of(resources.get("Font")) orelse return null;
    return fonts.get(key);
}

/// The glyph's characters, its box along the way its font sets it, from where it's set
/// to its advance's end: across, from a little below the baseline to the font's height
/// above it; down, the font's height centred on where it's set (9.7.4.3).
fn place(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(Char),
    glyph: text_font.Glyph,
    trm: Matrix,
    end: Matrix,
) !void {
    const height = @sqrt(trm.c * trm.c + trm.d * trm.d);
    if (!(height > 0)) return; // Drawn at no size, or at none a number gives: nothing to read
    const metrics = glyph.metrics;
    const thousandths = text_state.thousandths;
    // Where it's set from: its origin moved back by its position vector
    const set = trm.apply(metrics.origin[0] / thousandths, metrics.origin[1] / thousandths);
    // From where it's set to its advance's end, and where it's set across that
    const from: f32, const to: f32, const middle: f32 = switch (metrics.writing) {
        .horizontal => .{ trm.e, end.e, trm.f },
        .vertical => .{ set[1], end.f, set[0] },
    };
    const count = glyph.chars.len;
    assert(count <= text_font.chars_max);
    assert(height > 0); // As checked above, NaN included
    for (glyph.chars.slice(), 0..) |code_point, i| {
        // A ligature's letters share its box, each a slice of it
        const share = (to - from) / @as(f32, @floatFromInt(count));
        const start = from + share * @as(f32, @floatFromInt(i));
        const low = @min(start, start + share);
        const high = @max(start, start + share);
        const char: Char = switch (metrics.writing) {
            .horizontal => .{
                .code_point = code_point,
                .x0 = low,
                .x1 = high,
                .y0 = middle - height * below_share,
                .y1 = middle + height * (1 - below_share),
                .size = height,
                .writing = .horizontal,
            },
            .vertical => .{
                .code_point = code_point,
                .x0 = middle - height / 2,
                .x1 = middle + height / 2,
                .y0 = low,
                .y1 = high,
                .size = height,
                .writing = .vertical,
            },
        };
        try out.append(alloc, char);
    }
}

/// A sink that writes down what the walk hands it: each command's kind, and each
/// glyph's first character with the line width it was placed at and where the page's
/// units put its origin.
const Recorder = struct {
    doc: *Document,
    work: std.mem.Allocator,
    commands: std.ArrayList(u8) = .empty,
    glyphs: std.ArrayList(Seen) = .empty,
    images: u32 = 0,
    /// The description handed back for every glyph, as a Type 3 font's.
    description: ?GlyphDescription = null,
    /// The cell handed back for the first painting after a colour is set in a state,
    /// as a tiling pattern's.
    cell: ?Cell = null,
    cells_ended: u32 = 0,
    /// The soft mask group handed back for every graphics state set.
    mask: ?object.Ref = null,

    const Seen = struct { code_point: u21, width: f32, x: f32 };
    const Font = struct { text: text_font.Font };
    /// A state's line width, and whether a colour's set in it since it last painted.
    const State = Graphics(Font, struct { width: f32 = 0, asked: bool = false });

    pub fn font(recorder: *Recorder, named: Object) document.Error!?*Font {
        const dict = try recorder.doc.dict_of(named) orelse return null;
        const made = try recorder.work.create(Font);
        made.* = .{ .text = try text_font.Font.of(recorder.doc, recorder.work, dict) };
        return made;
    }

    // Assertions: a test's sink, writing down what it's handed, whatever it is.
    pub fn glyph(
        recorder: *Recorder,
        gs: *const State,
        placed: text_state.Placed,
    ) document.Error!?GlyphDescription {
        const code_point = placed.glyph.chars.slice()[0];
        const x = gs.page_ctm.apply(placed.at.e, placed.at.f)[0];
        const seen: Seen = .{ .code_point = code_point, .width = gs.paint.width, .x = x };
        try recorder.glyphs.append(recorder.work, seen);
        return recorder.description;
    }

    pub fn command(recorder: *Recorder, gs: *State, _: Dict, given: Command) document.Error!void {
        if (given == .line_width) gs.paint.width = given.line_width;
        if (given == .image) recorder.images += 1;
        // A painting that clips is noted as `clipping`
        const clips = given == .painting and given.painting.clip != null;
        try recorder.note(if (clips) "clipping" else @tagName(given));
    }

    pub fn color(recorder: *Recorder, gs: *State, _: Dict, _: Color) document.Error!void {
        try recorder.note("color");
        gs.paint.asked = recorder.cell != null;
    }

    /// The cell handed back for the first painting after a colour is set, as a tiling
    /// pattern's tile is made as it's first painted.
    pub fn ink_ready(recorder: *Recorder, gs: *State) document.Error!?Cell {
        if (!gs.paint.asked) return null;
        gs.paint.asked = false;
        try recorder.note("ink_ready");
        return recorder.cell;
    }

    pub fn cell_begun(recorder: *Recorder, gs: *State) document.Error!void {
        gs.paint = .{};
        try recorder.note("cell_begun");
    }

    /// Each cell run twice, as a coloured one is drawn on white and then on black.
    pub fn cell_ended(recorder: *Recorder) document.Error!?Cell {
        try recorder.note("cell_ended");
        recorder.cells_ended += 1;
        return if (recorder.cells_ended % 2 == 1) recorder.cell else null;
    }

    /// The mask handed back for every graphics state set.
    pub fn graphics_state(recorder: *Recorder, _: *State, _: Dict) document.Error!?object.Ref {
        try recorder.note("graphics_state");
        return recorder.mask;
    }

    pub fn mask_begun(recorder: *Recorder, _: *State) document.Error!void {
        try recorder.note("mask_begun");
    }

    pub fn mask_ended(recorder: *Recorder, _: *State) document.Error!void {
        try recorder.note("mask_ended");
    }

    pub fn group_begun(recorder: *Recorder, _: *State, _: Dict) document.Error!void {
        try recorder.note("group_begun");
    }

    pub fn group_ended(recorder: *Recorder, _: *State) document.Error!void {
        try recorder.note("group_ended");
    }

    fn note(recorder: *Recorder, name: []const u8) !void {
        try recorder.commands.appendSlice(recorder.work, name);
        try recorder.commands.append(recorder.work, ' ');
    }
};

/// `part` `count` times over, for a test's content.
fn repeated(comptime part: []const u8, comptime count: u32) []const u8 {
    comptime assert(count > 0);
    var out: []const u8 = "";
    for (0..count) |_| out = out ++ part;
    assert(out.len == part.len * count);
    return out;
}

/// `part` `count` times over, in `alloc`.
fn repeated_in(alloc: std.mem.Allocator, part: []const u8, count: u32) ![]const u8 {
    assert(part.len > 0);
    const out = try alloc.alloc(u8, part.len * count);
    for (0..count) |i| @memcpy(out[i * part.len ..][0..part.len], part);
    assert(out.len == part.len * count);
    return out;
}

/// A stream object's body holding `data`.
fn stream_of(alloc: std.mem.Allocator, dict: []const u8, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "<< {s} /Length {d} >>\nstream\n{s}\nendstream", .{
        dict, data.len, data,
    });
}

test "a form that draws itself is read once, not inside itself" {
    // Form 5 draws itself thirty times, as the page does: once, each `Do` unpacked the
    // form again, eight deep, until a quarter of a gigabyte ran out in under a second.
    // Read now in a megabyte, which once ran out at once
    const buffer = try std.testing.allocator.alloc(u8, 1 << 20);
    defer std.testing.allocator.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    const alloc = fixed.allocator();
    const show = comptime repeated("/X Do ", 30);
    const form_dict = "/Type /XObject /Subtype /Form /BBox [0 0 1 1] " ++
        "/Resources << /XObject << /X 5 0 R >> >>";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
            "/Resources << /XObject << /X 5 0 R >> >> >>",
        try stream_of(alloc, "", show),
        try stream_of(alloc, form_dict, "0 0 m " ++ show),
    });
    var doc = try Document.open(alloc, pdf, "");
    var recorder: Recorder = .{ .doc = &doc, .work = alloc };
    const page = doc.pages[0];
    const contents = try page_contents(&doc, alloc, page);
    const gs: Recorder.State = .{ .ctm = .{}, .paint = .{} };
    var budget: Budget = .unlimited; // A test's: no page pays for it
    try walk(&doc, alloc, &budget, &recorder, null, contents, page.resources, gs);
    // The page draws the form thirty times, each move it makes once, its own thirty
    // `Do`s passed over inside it, each drawing saved, clipped to its box and restored
    const moves = comptime repeated("save rectangle clipping move_to restore ", 30);
    try std.testing.expectEqualStrings(moves, recorder.commands.items);
}

test "a W clips the path its own content paints next, never the content that drew it" {
    // The form ends asking a clip of a path it never paints: once, the page's next
    // fill took that clip, and nothing after it was drawn outside that fill
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const work = arena.allocator();
    const pdf = try test_files.pdf(work, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
            "/Resources << /XObject << /X 5 0 R >> >> >>",
        try stream_of(work, "", "/X Do 0 0 1 1 re f W q Q 0 0 1 1 re f 0 0 1 1 re f"),
        try stream_of(work, "/Type /XObject /Subtype /Form /BBox [0 0 1 1]", "q Q W"),
    });
    var doc = try Document.open(work, pdf, "");
    var recorder: Recorder = .{ .doc = &doc, .work = work };
    const page = doc.pages[0];
    const contents = try page_contents(&doc, work, page);
    const gs: Recorder.State = .{ .ctm = .{}, .paint = .{} };
    var budget: Budget = .unlimited; // A test's: no page pays for it
    try walk(&doc, work, &budget, &recorder, null, contents, page.resources, gs);
    // The form's box its one clip; the page's own `W`, across its `q` and `Q`, the
    // clip of the path the page paints next, and of that one alone
    const commands = "save rectangle clipping save restore restore rectangle painting " ++
        "save restore rectangle clipping rectangle painting ";
    try std.testing.expectEqualStrings(commands, recorder.commands.items);
}

test "a page's content parts unpack to its most together, a part past what's left passed over" {
    // Two parts of 20 MB, in a page's memory a little past 32 MB: once each was unpacked
    // as if alone, the second ran the page's memory out and the page was lost, not the part
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const part_bytes = content_size_max / 8 * 5;
    const spaces = try alloc.alloc(u8, part_bytes);
    @memset(spaces, ' ');
    const compressed = try test_files.flate(alloc, spaces);
    const part = try stream_of(alloc, "/Filter /FlateDecode", compressed);
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents [4 0 R 5 0 R] >>",
        part,
        part,
    });
    var doc = try Document.open(alloc, pdf, "");
    const work = try alloc.alloc(u8, content_size_max + (1 << 20));
    var fixed = std.heap.FixedBufferAllocator.init(work);
    const contents = try page_contents(&doc, fixed.allocator(), doc.pages[0]);
    try std.testing.expectEqual(1, contents.len);
    try std.testing.expectEqual(part_bytes, contents[0].len);
}

test "content parts that hardly compress are read whole when what they make fits" {
    // Once a part took what it read and what it made together from the page's bound,
    // and a page of parts unpacking to most of it was cut short
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const part_bytes = content_size_max / 4;
    const noise = try alloc.alloc(u8, part_bytes);
    var prng = std.Random.DefaultPrng.init(0x6e6f6973);
    prng.random().bytes(noise);
    const compressed = try test_files.flate(alloc, noise);
    try std.testing.expect(compressed.len > part_bytes / 2); // It hardly compresses
    const part = try stream_of(alloc, "/Filter /FlateDecode", compressed);
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents [4 0 R 5 0 R 6 0 R] >>",
        part,
        part,
        part,
    });
    var doc = try Document.open(alloc, pdf, "");
    const contents = try page_contents(&doc, alloc, doc.pages[0]);
    try std.testing.expectEqual(3, contents.len);
    for (contents) |bytes| try std.testing.expectEqual(part_bytes, bytes.len);
}

test "content parts unpacking to nothing take what reading them took, never endless" {
    // Once a part was charged only what it made, and a page naming one that inflates
    // to nothing over and over read it for as long as the array went on
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const empty = try test_files.flate_of_nothing(alloc, 1 << 16);
    const part = try stream_of(alloc, "/Filter /FlateDecode", empty);
    const named = content_size_max / empty.len + 2; // Past what a page may unpack
    var contents: std.ArrayList(u8) = .empty;
    try contents.appendSlice(alloc, "<< /Type /Page /Parent 2 0 R /Contents [");
    for (0..named) |_| try contents.appendSlice(alloc, "4 0 R ");
    try contents.appendSlice(alloc, "] >>");
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        contents.items,
        part,
    });
    var doc = try Document.open(alloc, pdf, "");
    const decoded_before = doc.bytes_decoded;
    const read = try page_contents(&doc, alloc, doc.pages[0]);
    for (read) |bytes| try std.testing.expectEqual(0, bytes.len);
    // Read until the page's most, and no further
    const decoded = doc.bytes_decoded - decoded_before;
    try std.testing.expect(decoded >= content_size_max);
    try std.testing.expect(decoded < content_size_max + empty.len);
    try std.testing.expect(read.len < named);
}

test "a graphics state's font sets the text font and size, as Tf does" {
    // `/GS gs` with `/Font [Courier 9]` after `Tf` set another at 10: once, its font was
    // passed over and the text set in the other, at the other's size
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const size = 9;
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 6 0 R >> " ++
            "/ExtGState << /GS << /Font [5 0 R 9] >> >> >> >>",
        try stream_of(alloc, "", "/F1 10 Tf /GS gs BT (ab) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    var recorder: Recorder = .{ .doc = &doc, .work = alloc };
    const page = doc.pages[0];
    const contents = try page_contents(&doc, alloc, page);
    const gs: Recorder.State = .{ .ctm = .{}, .paint = .{} };
    var budget: Budget = .unlimited; // A test's: no page pays for it
    try walk(&doc, alloc, &budget, &recorder, null, contents, page.resources, gs);
    const seen = recorder.glyphs.items;
    try std.testing.expectEqual(2, seen.len);
    // Courier's every glyph 600 thousandths of an em, at the state's size
    const courier_advance = 0.6 * size;
    try std.testing.expectApproxEqAbs(courier_advance, seen[1].x - seen[0].x, 1e-4);
}

test "a sink is handed what the walk doesn't read, its own state saved and restored with q" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Text inside a `q` moved by `cm`, after it, in a form turned and moved by its
    // matrix, and after `Tf`s that name no font: one a number, one the empty name; a
    // picture drawn twice, read once, and a path of each kind of command
    const show = "q 7 w 2 0 0 2 10 20 cm BT /F1 10 Tf (a) Tj ET Q BT /F1 10 Tf (b) Tj ET " ++
        "/X1 Do BT (d) Tj ET 12 12 Tf BT (e) Tj ET BT /F1 10 Tf / 10 Tf (f) Tj ET " ++
        "/I1 Do /I1 Do 0 0 m 1 1 l 1 2 3 4 5 6 c 1 2 3 4 v 1 2 3 4 y 0 0 1 1 re h W* n " ++
        "0.5 g 1 0 0 RG /DeviceGray cs [2 1] 0 d /Name gs 1 J 1 j 4 M B*";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> " ++
            "/XObject << /X1 6 0 R /I1 7 0 R >> /ExtGState << /Name << /LW 1 >> >> >> >>",
        try stream_of(alloc, "", show),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>",
        try stream_of(alloc, "/Type /XObject /Subtype /Form /BBox [0 0 100 100] " ++
            "/Matrix [0 1 -1 0 30 40]", "3 w BT /F1 10 Tf (c) Tj ET"),
        try stream_of(alloc, "/Type /XObject /Subtype /Image /Width 1 /Height 1 " ++
            "/BitsPerComponent 8 /ColorSpace /DeviceGray", "\x80"),
    });
    var doc = try Document.open(alloc, pdf, "");
    var recorder: Recorder = .{ .doc = &doc, .work = alloc };
    var collector: Collector = .{ .alloc = alloc };
    const page = doc.pages[0];
    const contents = try page_contents(&doc, alloc, page);
    const gs: Recorder.State = .{ .ctm = .{}, .paint = .{} };
    var budget: Budget = .unlimited; // A test's: no page pays for it
    try walk(&doc, alloc, &budget, &recorder, &collector, contents, page.resources, gs);
    // The walk reads `cm`, `BT`, `Tf`, `Tj` and `Do` itself: the sink is handed the rest,
    // each as its command, `q` and `Q` and a form's bounds as saves and restores, a form
    // clipped to its box
    try std.testing.expectEqualStrings("save line_width text_end restore text_end " ++
        "save rectangle clipping line_width text_end restore text_end text_end text_end " ++
        "image image move_to line_to " ++
        "curve_to curve_to curve_to rectangle close clipping color color color_space " ++
        "dash graphics_state line_cap line_join miter_limit painting ", recorder.commands.items);
    try std.testing.expectEqual(@as(u32, 2), recorder.images);
    // Its line width saved by `q` and put back by `Q`, set in the form for it alone
    const want = [_]Recorder.Seen{
        .{ .code_point = 'a', .width = 7, .x = 10 },
        .{ .code_point = 'b', .width = 0, .x = 0 },
        .{ .code_point = 'c', .width = 3, .x = 30 },
        .{ .code_point = 'd', .width = 0, .x = 0 },
    };
    try std.testing.expectEqualSlices(Recorder.Seen, &want, recorder.glyphs.items);
    // Each glyph's characters collected by the walk, as the sink was handed it
    try std.testing.expectEqual(want.len, collector.list.items.len);
    for (want, collector.list.items) |wanted, got| {
        try std.testing.expectEqual(wanted.code_point, got.code_point);
    }
}

test "a Type 3 glyph's description runs as it's shown, never inside itself, uncoloured" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Each glyph's description: uncoloured (`d1`), so its colour is the text's, and
    // showing a glyph itself, whose description is its own, not run again inside it
    const description = "0 0 0 0 1 1 d1 1 0 0 rg 0 0 m BT /F1 1 Tf (c) Tj ET";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
            "/Resources << /Font << /F1 5 0 R >> >> >>",
        try stream_of(alloc, "", "BT /F1 10 Tf (ab) Tj ET 0 g"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>",
        try stream_of(alloc, "", description),
    });
    var doc = try Document.open(alloc, pdf, "");
    var recorder: Recorder = .{ .doc = &doc, .work = alloc };
    recorder.description = .{ .ref = .{ .num = 6, .gen = 0 }, .matrix = .{}, .resources = null };
    var collector: Collector = .{ .alloc = alloc };
    const page = doc.pages[0];
    const contents = try page_contents(&doc, alloc, page);
    const gs: Recorder.State = .{ .ctm = .{}, .paint = .{} };
    var budget: Budget = .unlimited; // A test's: no page pays for it
    try walk(&doc, alloc, &budget, &recorder, &collector, contents, page.resources, gs);
    // Each glyph's drawing saved and put back, its colour passed over, the page's not
    try std.testing.expectEqualStrings("save move_to text_end restore " ++
        "save move_to text_end restore text_end color ", recorder.commands.items);
    // The glyphs inside each shown too, at the place its glyph space puts them
    const seen = recorder.glyphs.items;
    try std.testing.expectEqual(4, seen.len);
    for (seen, "acbc") |glyph, char| try std.testing.expectEqual(@as(u21, char), glyph.code_point);
    try std.testing.expectEqual(seen[0].x, seen[1].x);
    // The page's characters its own glyphs', none of those its glyphs draw
    try std.testing.expectEqual(2, collector.list.items.len);
    try std.testing.expectEqual(@as(u21, 'b'), collector.list.items[1].code_point);
}

test "optional content not shown sets the state and paths but paints and reads nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Group 6 off: what it marks, with what's marked inside it, and a form and a picture
    // of its own, painted nothing; its glyph placed, moving the text on, but not read
    const show = "/OC /G BDC 2 w 0 0 m 1 1 l S /Other BMC BT /F1 10 Tf (a) Tj ET EMC " ++
        "/I1 Do EMC EMC BT /F1 10 Tf (b) Tj ET /X1 Do /I1 Do /I2 Do";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R /OCProperties << /OCGs [6 0 R] " ++
            "/D << /OFF [6 0 R] >> >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> " ++
            "/Properties << /G 6 0 R >> /XObject << /X1 7 0 R /I1 8 0 R /I2 9 0 R >> >> >>",
        try stream_of(alloc, "", show),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>",
        "<< /Type /OCG /Name (hidden) >>",
        try stream_of(alloc, "/Type /XObject /Subtype /Form /BBox [0 0 1 1] /OC 6 0 R", "0 0 m"),
        try stream_of(alloc, "/Type /XObject /Subtype /Image /Width 1 /Height 1 " ++
            "/BitsPerComponent 8 /ColorSpace /DeviceGray", "\x80"),
        try stream_of(alloc, "/Type /XObject /Subtype /Image /Width 1 /Height 1 " ++
            "/BitsPerComponent 8 /ColorSpace /DeviceGray /OC 6 0 R", "\x80"),
    });
    var doc = try Document.open(alloc, pdf, "");
    var recorder: Recorder = .{ .doc = &doc, .work = alloc };
    var collector: Collector = .{ .alloc = alloc };
    const page = doc.pages[0];
    const contents = try page_contents(&doc, alloc, page);
    const gs: Recorder.State = .{ .ctm = .{}, .paint = .{} };
    var budget: Budget = .unlimited; // A test's: no page pays for it
    try walk(&doc, alloc, &budget, &recorder, &collector, contents, page.resources, gs);
    // The path made and ended unpainted, the hidden pictures and form not handed over
    try std.testing.expectEqualStrings("line_width move_to line_to painting text_end " ++
        "text_end image ", recorder.commands.items);
    try std.testing.expectEqual(@as(u32, 1), recorder.images);
    try std.testing.expectEqual(1, recorder.glyphs.items.len);
    try std.testing.expectEqual(1, collector.list.items.len);
    try std.testing.expectEqual(@as(u21, 'b'), collector.list.items[0].code_point);
}

test "a pattern's cell runs in a state of its own, as often as asked, never inside itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // The cell sets its own pattern: refused, not run inside itself
    const cell = "BT /F1 1 Tf (c) Tj ET /P scn";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
            "/Resources << /Font << /F1 5 0 R >> >> >>",
        try stream_of(alloc, "", "7 w /P scn BT /F1 10 Tf (a) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>",
        try stream_of(alloc, "/PatternType 1 /BBox [0 0 1 1]", cell),
    });
    var doc = try Document.open(alloc, pdf, "");
    var recorder: Recorder = .{ .doc = &doc, .work = alloc };
    const ref: object.Ref = .{ .num = 6, .gen = 0 };
    const unpacked = (try content_of(&doc, alloc, ref, content_size_max)).?;
    recorder.cell = .{
        .ref = ref,
        .content = unpacked,
        .matrix = .{},
        .resources = null,
        .uncolored = false,
    };
    var collector: Collector = .{ .alloc = alloc };
    const page = doc.pages[0];
    const contents = try page_contents(&doc, alloc, page);
    const gs: Recorder.State = .{ .ctm = .{}, .paint = .{} };
    var budget: Budget = .unlimited; // A test's: no page pays for it
    try walk(&doc, alloc, &budget, &recorder, &collector, contents, page.resources, gs);
    // Run twice as the text is shown, each begun, saved, clipped to its box, put back and
    // ended, its own text not waiting on the colour it sets after
    const run = "cell_begun save rectangle clipping text_end color restore cell_ended ";
    const commands = "line_width color ink_ready " ++ run ++ run ++ "text_end ";
    try std.testing.expectEqualStrings(commands, recorder.commands.items);
    // Its text drawn in its own state, at its own origin, none of it the page's
    const seen = recorder.glyphs.items;
    try std.testing.expectEqual(3, seen.len);
    for (seen, "cca") |glyph, char| try std.testing.expectEqual(@as(u21, char), glyph.code_point);
    try std.testing.expectEqual(@as(f32, 0), seen[0].width);
    try std.testing.expectEqual(@as(f32, 7), seen[2].width);
    try std.testing.expectEqual(1, collector.list.items.len);
}

test "text whose pattern's cell is refused is shown once, not read again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // The cell shows its text in its own pattern: refused, as it would run inside itself
    const cell = "/P scn BT /F1 1 Tf (c) Tj ET";
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
            "/Resources << /Font << /F1 5 0 R >> >> >>",
        try stream_of(alloc, "", "/P scn BT /F1 10 Tf (a) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>",
        try stream_of(alloc, "/PatternType 1 /BBox [0 0 1 1]", cell),
    });
    var doc = try Document.open(alloc, pdf, "");
    var recorder: Recorder = .{ .doc = &doc, .work = alloc };
    const ref: object.Ref = .{ .num = 6, .gen = 0 };
    const unpacked = (try content_of(&doc, alloc, ref, content_size_max)).?;
    recorder.cell = .{
        .ref = ref,
        .content = unpacked,
        .matrix = .{},
        .resources = null,
        .uncolored = false,
    };
    var collector: Collector = .{ .alloc = alloc };
    const page = doc.pages[0];
    const contents = try page_contents(&doc, alloc, page);
    const gs: Recorder.State = .{ .ctm = .{}, .paint = .{} };
    var budget: Budget = .unlimited; // A test's: no page pays for it
    try walk(&doc, alloc, &budget, &recorder, &collector, contents, page.resources, gs);
    // The cell run twice, its text shown once each run, then the page's once
    const seen = recorder.glyphs.items;
    try std.testing.expectEqual(3, seen.len);
    for (seen, "cca") |glyph, char| try std.testing.expectEqual(@as(u21, char), glyph.code_point);
    try std.testing.expectEqual(1, collector.list.items.len);
}

test "each painting operator closes, fills and strokes as the spec says" {
    const fill_stroke = painting_of(.B, null);
    try std.testing.expect(!fill_stroke.close);
    try std.testing.expectEqual(@as(?Rule, .nonzero), fill_stroke.fill);
    try std.testing.expect(fill_stroke.stroke);
    const b_star = painting_of(.@"b*", null);
    try std.testing.expect(b_star.close);
    try std.testing.expectEqual(@as(?Rule, .even_odd), b_star.fill);
    const none = painting_of(.n, .even_odd);
    try std.testing.expect(none.fill == null);
    try std.testing.expect(!none.stroke);
}

test "a page of more operators than its work pays for is walked to its budget, the rest left" {
    // `q Q` over and over, on the page and in a form it draws, together past what a
    // page's work pays for, the form as long as a page's forms may be and its work
    // running out halfway through it: once, the walk read every operator however long
    // that took, and only drawing was charged
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pair = "q Q ";
    const pair_work = 2 * turn_work + pair.len * byte_work;
    const page_work = device.page_work_max(device.target);
    const form_pairs: u32 = forms_walked_max / pair.len;
    const page_pairs: u32 = @intCast((page_work - form_pairs * pair_work / 2) / pair_work);
    const pairs = page_pairs + form_pairs;
    assert(pairs * pair_work > page_work); // Past what the page pays for
    assert(page_pairs * pair_work < page_work); // Within it before the form
    const form = try repeated_in(alloc, pair, form_pairs);
    const head = "0 0 1 1 re f BT /F1 10 Tf (a) Tj ET ";
    const draw = "/X Do ";
    const page_content = try std.mem.concat(alloc, u8, &.{
        head, try repeated_in(alloc, pair, page_pairs), draw, "BT /F1 10 Tf (b) Tj ET 0 0 1 1 re f",
    });
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
            "/Resources << /Font << /F1 5 0 R >> /XObject << /X 6 0 R >> >> >>",
        try stream_of(alloc, "", page_content),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>",
        try stream_of(alloc, "/Type /XObject /Subtype /Form /BBox [0 0 1 1]", form),
    });
    var doc = try Document.open(alloc, pdf, "");
    const page = doc.pages[0];
    const contents = try page_contents(&doc, alloc, page);
    const gs: Recorder.State = .{ .ctm = .{}, .paint = .{} };
    var recorder: Recorder = .{ .doc = &doc, .work = alloc };
    var collector: Collector = .{ .alloc = alloc };
    var budget: Budget = .{ .left = page_work };
    try walk(&doc, alloc, &budget, &recorder, &collector, contents, page.resources, gs);
    try std.testing.expectEqual(@as(u64, 0), budget.left);
    // What came before is kept: the square filled, the `a` placed and collected
    const commands = recorder.commands.items;
    const first = "rectangle painting text_end save restore ";
    try std.testing.expect(std.mem.startsWith(u8, commands, first));
    try std.testing.expectEqual(1, recorder.glyphs.items.len);
    try std.testing.expectEqual(@as(u21, 'a'), recorder.glyphs.items[0].code_point);
    try std.testing.expectEqual(1, collector.list.items.len);
    // The form left as though it ended where the work ran out, each of its saves
    // restored, and nothing after it read: no `b`, no second square
    const saves = std.mem.count(u8, commands, "save ");
    try std.testing.expectEqual(saves, std.mem.count(u8, commands, "restore "));
    try std.testing.expectEqual(1, std.mem.count(u8, commands, "painting "));
    // Its `q Q`s walked as many as the work paid for, the page's own operators first
    const walked: u64 = saves - 1; // But the form's own
    try std.testing.expect(walked < pairs);
    try std.testing.expect(walked * pair_work <= page_work);
    const head_work_most = (head.len + draw.len) * (turn_work + byte_work);
    try std.testing.expect((walked + 1) * pair_work + head_work_most >= page_work);
    // With all the work there is, the page is walked whole
    var whole: Recorder = .{ .doc = &doc, .work = alloc };
    var unlimited: Budget = .unlimited;
    try walk(&doc, alloc, &unlimited, &whole, null, contents, page.resources, gs);
    try std.testing.expectEqual(2, whole.glyphs.items.len);
    try std.testing.expectEqual(2, std.mem.count(u8, whole.commands.items, "painting "));
}

test "a soft mask's group run before a form leaves it the forms' bytes, drawn as it's read" {
    // A mask's group, then a form of as many bytes as a page's forms may take: once the
    // group was charged to the forms' bytes, so the drawing, which runs it, refused the
    // form, where the text read, which never runs a mask, read its text
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const show = "BT /F1 10 Tf (f) Tj ET";
    const form = try alloc.alloc(u8, forms_walked_max);
    @memset(form, ' ');
    @memcpy(form[0..show.len], show);
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> " ++
            "/XObject << /X 7 0 R >> /ExtGState << /G << /CA 1 >> >> >> >>",
        try stream_of(alloc, "", "/G gs /X Do"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>",
        try stream_of(alloc, "/Type /XObject /Subtype /Form /BBox [0 0 1 1]", "0 0 1 1 re f"),
        try stream_of(alloc, "/Type /XObject /Subtype /Form /BBox [0 0 1 1]", form),
    });
    var doc = try Document.open(alloc, pdf, "");
    const page = doc.pages[0];
    const contents = try page_contents(&doc, alloc, page);
    const gs: Recorder.State = .{ .ctm = .{}, .paint = .{} };
    var collected: [2]Collector = @splat(.{ .alloc = alloc });
    // As the drawing walks it, the mask's group run; as the text read does, never
    for (&collected, [_]?object.Ref{ .{ .num = 6, .gen = 0 }, null }) |*collector, mask| {
        var recorder: Recorder = .{ .doc = &doc, .work = alloc, .mask = mask };
        var budget: Budget = .unlimited; // A test's: no page pays for it
        try walk(&doc, alloc, &budget, &recorder, collector, contents, page.resources, gs);
        const begun = std.mem.count(u8, recorder.commands.items, "mask_begun ");
        try std.testing.expectEqual(@intFromBool(mask != null), begun);
    }
    try std.testing.expectEqual(1, collected[0].list.items.len);
    const drawn = std.mem.sliceAsBytes(collected[0].list.items);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(collected[1].list.items), drawn);
}
