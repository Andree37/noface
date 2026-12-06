//! A page's content walked (ISO 32000-1, 8.4, 8.10 and 9): its operators read in turn
//! with the graphics state, and those that place text interpreted here alone: `q` and
//! `Q`, `cm`, forms (`Do`), fonts (`Tf`) and the text operators (text_state.zig). The
//! renderer draws a page (render/page.zig) and text extraction reads it (text.zig) each
//! through this one walk, with a sink of its own for what it does with the rest, and
//! each glyph's characters are collected here, as it's placed: so the two place every
//! character by the same steps on the same numbers, and a highlight saved by its
//! characters' places in one is found in the other, whichever of them changes.
//!
//! A walk keeps a `Graphics(Font, Paint)`: `Font` how its sink sets text, its text's font
//! as its `text`, and `Paint` the sink's own part of the state. Its sink has:
//!   `font(sink, named) !?*Font`: the font the resources name, `named` as they give it;
//!   `glyph(sink, gs, placed) !void`: a glyph placed, its characters already collected;
//!   `xobject(sink, gs, resources, op) !bool`: a `Do`, true when the sink drew what it
//!     names (a picture), else read here as a form;
//!   `operate(sink, gs, resources, op) !void`: any other operator this doesn't read.
const std = @import("std");
const assert = std.debug.assert;
const object = @import("object.zig");
const content = @import("content.zig");
const document = @import("document.zig");
const text_font = @import("text_font.zig");
const text_state = @import("text_state.zig");
const matrix = @import("matrix.zig");
const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;
const Matrix = matrix.Matrix;

/// Forms drawn inside forms this deep at most: deeper ones are passed over.
const forms_depth_max = 8;
/// Graphics states saved (`q`) at once, at most; past it a `q` saves nothing.
const saved_max = 64;
/// The most a page's content stream may hold once unpacked.
const content_size_max = 32 << 20;
/// A character's box reaches this share of its font's height below the baseline, the
/// rest above it: a descender's room.
const below_share = 0.2;

/// One character placed on the page: its box in page units, y up.
pub const Char = struct {
    code_point: u21,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    size: f32, // Its height on the page, the font size as drawn
};

/// A page's characters, collected as the walk places its glyphs, in the order its
/// content places them, invisible ones too.
pub const Collector = struct {
    alloc: std.mem.Allocator,
    list: std.ArrayList(Char) = .empty,

    /// Glyph `placed`'s characters, `ctm` taking its user space to the page's own
    /// units: the current transformation of a walk that starts at none.
    fn add(c: *Collector, placed: text_state.Placed, ctm: Matrix) error{OutOfMemory}!void {
        const count = c.list.items.len;
        const t = placed.through(ctm);
        try place(c.alloc, &c.list, placed.glyph, t.trm, t.end);
        assert(c.list.items.len >= count);
        assert(c.list.items.len - count <= text_font.chars_max);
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
        text: text_state.State = .{},
        /// Set with `text.font`, its text's font, or with neither.
        font: ?*Font = null,
        paint: Paint,
    };
}

/// The page's content streams, joined in `work`: `/Contents` may be one stream or an
/// array.
pub fn page_contents(
    doc: *Document,
    work: std.mem.Allocator,
    page: document.Page,
) document.Error![]const u8 {
    const c = page.dict.get("Contents") orelse return "";
    const refs: []const Object = switch (c) {
        .ref => &.{c},
        .array => |a| a,
        else => return "",
    };
    var joined: std.ArrayList(u8) = .empty;
    assert(refs.len <= std.math.maxInt(u32));
    for (refs) |r| {
        if (r != .ref) continue;
        const s = try doc.stream(work, r.ref) orelse continue;
        const d = doc.decoded(work, s, content_size_max) catch |err| {
            try document.pass_over(err);
            continue; // A broken part: the rest
        };
        if (d.undecoded != null) continue;
        try joined.appendSlice(work, d.bytes);
        try joined.append(work, '\n'); // Streams join between tokens, never inside one
        assert(joined.items[joined.items.len - 1] == '\n');
    }
    return joined.items;
}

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
        /// The form object it reads, by number; null for the page's own content.
        form: ?u32,
        gs: State,
        saved: [saved_max]State = undefined,
        depth: u32 = 0,
        machine: text_state.Machine = .{},
    };
}

/// A form's content unpacked, and its dictionary: read once a page, however often its
/// content draws it.
const Form = struct { bytes: []const u8, dict: Dict };

/// The forms a page's walk has read, by object number.
const Forms = std.AutoHashMapUnmanaged(u32, Form);

/// Walks the content `stream` with `resources` from state `gs`, forms inside it read in
/// turn on a stack of fixed depth, through `sink`, each glyph's characters put in
/// `collector` when given: all of them once it returns, some of them when it fails.
/// What the walk reads, its operands and forms, lives in `work`, the page's memory.
pub fn walk(
    doc: *Document,
    work: std.mem.Allocator,
    sink: anytype,
    collector: ?*Collector,
    stream: []const u8,
    resources: Dict,
    gs: anytype,
) document.Error!void {
    const F = Frame(@TypeOf(gs));
    var frames: [forms_depth_max]F = undefined;
    frames[0] = .{ .reader = .init(stream), .resources = resources, .form = null, .gs = gs };
    var depth: u32 = 1;
    var forms: Forms = .empty;
    assert(gs.text.mode <= 7);
    // Each turn reads one operator of the top stream; a stream has fewer than its bytes
    for (0..content_size_max) |_| {
        if (depth == 0) return;
        const f = &frames[depth - 1];
        const op = try f.reader.next(work) orelse {
            depth -= 1;
            continue;
        };
        assert(depth <= forms_depth_max);
        if (op.operator == .Do) {
            if (try sink.xobject(&f.gs, f.resources, op)) continue; // A picture, drawn
            if (depth == forms_depth_max) continue; // Too deep: passed over
            if (try form(F, doc, work, &forms, frames[0..depth], op)) |next| {
                frames[depth] = next;
                depth += 1;
            }
            continue;
        }
        try operate(F, doc, sink, collector, f, op);
    }
}

/// The form `Do` names, as a frame to read with its own resources and matrix, read
/// once a page into `forms`; null for a picture, anything else, or a form already
/// being read in `frames`, which would draw itself without end.
fn form(
    comptime F: type,
    doc: *Document,
    work: std.mem.Allocator,
    forms: *Forms,
    frames: []const F,
    op: content.Op,
) document.Error!?F {
    assert(op.operator == .Do);
    assert(frames.len > 0);
    const f = &frames[frames.len - 1];
    if (op.operands.len != 1) return null;
    const name = op.operands[0].as_name() orelse return null;
    const xobjects = try doc.dict_of(f.resources.get("XObject")) orelse return null;
    const ref = xobjects.get(name) orelse return null;
    if (ref != .ref) return null;
    for (frames) |reading| {
        if (reading.form == ref.ref.num) return null; // Inside itself
    }
    const found = try forms.getOrPut(work, ref.ref.num);
    if (!found.found_existing) {
        found.value_ptr.* = try form_read(doc, work, ref.ref) orelse {
            forms.removeByPtr(found.key_ptr);
            return null;
        };
    }
    const read = found.value_ptr.*;
    var gs = f.gs;
    if (read.dict.get("Matrix")) |m| {
        const v = try doc.deref(m);
        const fm: ?Matrix = if (v == .array) Matrix.of(v.array) else null;
        if (fm) |form_matrix| {
            gs.ctm = form_matrix.then(gs.ctm);
            gs.page_ctm = form_matrix.then(gs.page_ctm);
        }
    }
    const resources = try doc.dict_of(read.dict.get("Resources")) orelse f.resources;
    assert(read.bytes.len <= content_size_max);
    return .{ .reader = .init(read.bytes), .resources = resources, .form = ref.ref.num, .gs = gs };
}

/// Form `ref`'s content unpacked into `work` and its dictionary; null when it isn't a
/// form, or its content can't be read.
fn form_read(doc: *Document, work: std.mem.Allocator, ref: object.Ref) document.Error!?Form {
    const s = try doc.stream(work, ref) orelse return null;
    const subtype = (s.dict.get("Subtype") orelse return null).as_name() orelse return null;
    if (!std.mem.eql(u8, subtype, "Form")) return null;
    const d = doc.decoded(work, s, content_size_max) catch |err| {
        try document.pass_over(err);
        return null;
    };
    if (d.undecoded != null) return null; // A picture codec's bytes are no content
    assert(d.bytes.len <= content_size_max);
    return .{ .bytes = d.bytes, .dict = s.dict };
}

/// One operator: the state this reads, the glyphs a text-showing one places, and the
/// sink's for the rest.
fn operate(
    comptime F: type,
    doc: *Document,
    sink: anytype,
    collector: ?*Collector,
    f: *F,
    op: content.Op,
) document.Error!void {
    const o = op.operands;
    assert(o.len <= content.operands_max);
    assert(op.operator != .Do); // Read by the walk itself
    if (content.subset(Own, op.operator)) |own| switch (own) {
        .q => {
            if (f.depth < saved_max) f.saved[f.depth] = f.gs;
            f.depth += 1;
        },
        .Q => {
            if (f.depth == 0) return; // A Q with no q before it: nothing to restore
            f.depth -= 1;
            if (f.depth < saved_max) f.gs = f.saved[f.depth];
        },
        .cm => if (Matrix.of(o)) |m| {
            f.gs.ctm = m.then(f.gs.ctm);
            f.gs.page_ctm = m.then(f.gs.page_ctm);
        },
        .Tf => if (o.len == 2) try set_font(F, doc, sink, f, o),
    } else if (content.subset(text_state.Operator, op.operator)) |text| {
        const P = Placer(@TypeOf(sink), @TypeOf(f.gs));
        var placer: P = .{ .sink = sink, .gs = &f.gs, .collector = collector };
        try f.machine.apply(&f.gs.text, text, o, &placer);
    } else try sink.operate(&f.gs, f.resources, op);
}

/// The operators the walk reads itself, beside the text object's and `Do`: the
/// graphics state saved and restored, the transformation, and the font.
const Own = enum { q, Q, cm, Tf };

/// `Tf`: the font its name gives and its size, the sink's font and its text's together.
fn set_font(
    comptime F: type,
    doc: *Document,
    sink: anytype,
    f: *F,
    o: []const Object,
) document.Error!void {
    assert(o.len == 2);
    const named = try font_named(doc, f.resources, o[0]);
    f.gs.font = if (named) |n| try sink.font(n) else null;
    f.gs.text.font = if (f.gs.font) |set| &set.text else null;
    f.gs.text.size = @floatCast(o[1].number() orelse 0);
    assert((f.gs.font == null) == (f.gs.text.font == null));
}

/// The font `name` names in `resources`, as they give it: a reference or the font's
/// dictionary itself. Null for none, or for a name that isn't one.
fn font_named(doc: *Document, resources: Dict, name: Object) document.Error!?Object {
    const n = name.as_name() orelse return null;
    if (n.len == 0) return null; // `/` alone: no font has it as its key
    const fonts = try doc.dict_of(resources.get("Font")) orelse return null;
    return fonts.get(n);
}

/// Hands each glyph the text state places to the sink, its characters collected first.
fn Placer(comptime SinkPointer: type, comptime State: type) type {
    // The sink handed by pointer, as what it's handed changes it: fonts read, pages drawn
    comptime assert(@typeInfo(SinkPointer).pointer.size == .one);
    comptime assert(!@typeInfo(SinkPointer).pointer.attrs.@"const");
    return struct {
        sink: SinkPointer,
        gs: *const State,
        collector: ?*Collector,

        pub fn glyph(p: *@This(), placed: text_state.Placed) document.Error!void {
            if (p.collector) |c| try c.add(placed, p.gs.page_ctm);
            try p.sink.glyph(p.gs, placed);
        }
    };
}

/// The glyph's characters, its box from its origin to its advance, from a little below
/// the baseline to the font's height above it.
fn place(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(Char),
    g: text_font.Glyph,
    trm: Matrix,
    end: Matrix,
) !void {
    const height = @sqrt(trm.c * trm.c + trm.d * trm.d);
    if (!(height > 0)) return; // Drawn at no size, or at none a number gives: nothing to read
    const x0 = trm.e;
    const x1 = end.e;
    const y = trm.f;
    const n = g.chars.len;
    assert(n <= text_font.chars_max);
    assert(height > 0); // As checked above, NaN included
    for (g.chars.slice(), 0..) |cp, i| {
        // A ligature's letters share its box, each a slice of it
        const share = (x1 - x0) / @as(f32, @floatFromInt(n));
        const left = x0 + share * @as(f32, @floatFromInt(i));
        try out.append(alloc, .{
            .code_point = cp,
            .x0 = @min(left, left + share),
            .x1 = @max(left, left + share),
            .y0 = y - height * below_share,
            .y1 = y + height * (1 - below_share),
            .size = height,
        });
    }
}

/// A sink that writes down what the walk hands it: the operators it's left, each glyph's
/// first character with the line width it was placed at and where the page's units put
/// its origin, and how many `Do`s it was asked to draw.
const Recorder = struct {
    doc: *Document,
    work: std.mem.Allocator,
    ops: std.ArrayList(u8) = .empty,
    glyphs: std.ArrayList(Seen) = .empty,
    xobjects: u32 = 0,

    const Seen = struct { code_point: u21, width: f32, x: f32 };
    const Font = struct { text: text_font.Font };
    const State = Graphics(Font, struct { width: f32 = 0 });

    pub fn font(r: *Recorder, named: Object) document.Error!?*Font {
        const dict = try r.doc.dict_of(named) orelse return null;
        const f = try r.work.create(Font);
        f.* = .{ .text = try text_font.Font.of(r.doc, r.work, dict) };
        return f;
    }

    pub fn glyph(r: *Recorder, gs: *const State, placed: text_state.Placed) document.Error!void {
        const cp = placed.glyph.chars.slice()[0];
        const x = gs.page_ctm.apply(placed.at.e, placed.at.f)[0];
        try r.glyphs.append(r.work, .{ .code_point = cp, .width = gs.paint.width, .x = x });
    }

    pub fn xobject(r: *Recorder, _: *State, _: Dict, _: content.Op) document.Error!bool {
        r.xobjects += 1;
        return false;
    }

    pub fn operate(r: *Recorder, gs: *State, _: Dict, op: content.Op) document.Error!void {
        if (op.operator == .w) gs.paint.width = @floatCast(op.operands[0].number().?);
        try r.ops.appendSlice(r.work, @tagName(op.operator));
        try r.ops.append(r.work, ' ');
    }
};

/// `s` `n` times over, for a test's content.
fn repeated(comptime s: []const u8, comptime n: u32) []const u8 {
    comptime assert(n > 0);
    var out: []const u8 = "";
    for (0..n) |_| out = out ++ s;
    assert(out.len == s.len * n);
    return out;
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
    const form_body = "<< /Type /XObject /Subtype /Form /BBox [0 0 1 1] " ++
        "/Resources << /XObject << /X 5 0 R >> >> /Length 180 >>\nstream\n" ++ show ++
        "\nendstream";
    const pdf = try document.test_pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
            "/Resources << /XObject << /X 5 0 R >> >> >>",
        "<< /Length 180 >>\nstream\n" ++ show ++ "\nendstream",
        form_body,
    });
    var doc = try Document.open(alloc, pdf, "");
    var recorder: Recorder = .{ .doc = &doc, .work = alloc };
    const page = doc.pages[0];
    const contents = try page_contents(&doc, alloc, page);
    const gs: Recorder.State = .{ .ctm = .{}, .paint = .{} };
    try walk(&doc, alloc, &recorder, null, contents, page.resources, gs);
    // The page's thirty, and each of those reads the form's thirty, passed over inside it
    try std.testing.expectEqual(30 + 30 * 30, recorder.xobjects);
}

test "a sink is left what the walk doesn't read, its own state saved and restored with q" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Text inside a `q` moved by `cm`, after it, in a form turned and moved by its
    // matrix, and after `Tf`s that name no font: one a number, one the empty name
    const show = "q 7 w 2 0 0 2 10 20 cm BT /F1 10 Tf (a) Tj ET Q BT /F1 10 Tf (b) Tj ET " ++
        "/X1 Do BT (d) Tj ET 12 12 Tf BT (e) Tj ET BT /F1 10 Tf / 10 Tf (f) Tj ET";
    const stream_format = "<< /Length {d} >>\nstream\n{s}\nendstream";
    const stream = try std.fmt.allocPrint(alloc, stream_format, .{ show.len, show });
    const pdf = try document.test_pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
            "/Resources << /Font << /F1 5 0 R >> /XObject << /X1 6 0 R >> >> >>",
        stream,
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 100 100] /Matrix [0 1 -1 0 30 40] " ++
            "/Length 26 >>\nstream\n3 w BT /F1 10 Tf (c) Tj ET\nendstream",
    });
    var doc = try Document.open(alloc, pdf, "");
    var recorder: Recorder = .{ .doc = &doc, .work = alloc };
    var collector: Collector = .{ .alloc = alloc };
    const page = doc.pages[0];
    const contents = try page_contents(&doc, alloc, page);
    const gs: Recorder.State = .{ .ctm = .{}, .paint = .{} };
    try walk(&doc, alloc, &recorder, &collector, contents, page.resources, gs);
    // The walk reads `q`, `Q`, `cm`, `BT`, `Tf` and `Tj` itself: the sink sees the rest
    try std.testing.expectEqualStrings("w ET ET w ET ET ET ET ", recorder.ops.items);
    try std.testing.expectEqual(@as(u32, 1), recorder.xobjects);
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
    for (want, collector.list.items) |w, c| try std.testing.expectEqual(w.code_point, c.code_point);
}
