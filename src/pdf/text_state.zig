//! The text state and the text object's matrices (ISO 32000-1, 9.3 and 9.4): what both
//! the text a page gives (text.zig) and the renderer's drawing of it read through, so a
//! glyph sits in the same place for both. The caller keeps `State` in its graphics
//! state (saved by `q`) and sets the font itself (`Tf`), as the two look fonts up
//! differently; `Machine` holds the text and line matrices of the text object.
const std = @import("std");
const assert = std.debug.assert;
const object = @import("object.zig");
const content = @import("content.zig");
const text_font = @import("text_font.zig");
const matrix = @import("matrix.zig");
const Object = object.Object;
const Matrix = matrix.Matrix;

/// Text rendering modes (`Tr`, 9.3.6): 0 fill, 1 stroke, 2 both, 3 neither, and 4 to 7
/// the same, each adding the glyphs to the clip. The last, neither drawn and clipping,
/// is the highest a mode can be; one past it is read as filling, the first.
pub const mode_fill = 0;
pub const mode_invisible_clip = 7;
/// Glyph widths and `TJ`'s adjustments are in thousandths of a unit of text space
/// (9.2.4, 9.4.3); `Tz` is a percentage (9.3.4).
const thousandths = 1000;
const percent = 100;

/// What text is drawn with, saved and restored with the graphics state (9.3.1).
pub const State = struct {
    font: ?*const text_font.Font = null,
    size: f32 = 0,
    char_spacing: f32 = 0, // Tc
    word_spacing: f32 = 0, // Tw
    scale: f32 = 1, // Tz, as a share
    leading: f32 = 0, // TL
    rise: f32 = 0, // Ts
    mode: u8 = mode_fill, // Tr, `mode_invisible_clip` at most
};

/// One glyph placed: its matrix from glyph space (an em of 1) to user space, and where
/// its advance ends there, before the current transformation: whoever reads or draws it
/// takes both on through the one it keeps (`through`).
pub const Placed = struct {
    glyph: text_font.Glyph,
    at: Matrix,
    end: Matrix,

    /// Its rendering matrix and its advance's end (9.4.4), through `ctm`.
    pub fn through(p: Placed, ctm: Matrix) Through {
        return .{ .trm = p.at.then(ctm), .end = p.end.then(ctm) };
    }
};

/// A glyph placed, through a current transformation: from glyph space, and where its
/// advance ends.
pub const Through = struct { trm: Matrix, end: Matrix };

/// The text operators that set the text state and the text object's matrices (9.3 and
/// 9.4.2): all but `Tf`, which the caller sets, and `ET`, which ends the object and
/// changes nothing read here.
pub const Setting = enum { BT, Tc, Tw, Tz, TL, Ts, Tr, Td, TD, Tm, @"T*" };
/// The text-showing operators (9.4.3).
pub const Showing = enum { Tj, @"'", @"\"", TJ };

/// The text object's matrices: the text matrix and the start of its line.
pub const Machine = struct {
    tm: Matrix = .{},
    tlm: Matrix = .{},

    /// Applies text operator `operator` with its operands `o`; one with the wrong
    /// operands changes nothing.
    pub fn apply(m: *Machine, t: *State, operator: Setting, o: []const Object) void {
        assert(o.len <= content.operands_max);
        switch (operator) {
            .BT => m.* = .{},
            .Tc => if (one(o)) |v| {
                t.char_spacing = @floatCast(v);
            },
            .Tw => if (one(o)) |v| {
                t.word_spacing = @floatCast(v);
            },
            .Tz => if (one(o)) |v| {
                t.scale = @floatCast(v / percent);
            },
            .TL => if (one(o)) |v| {
                t.leading = @floatCast(v);
            },
            .Ts => if (one(o)) |v| {
                t.rise = @floatCast(v);
            },
            .Tr => if (one(o)) |v| {
                const known = v >= mode_fill and v <= mode_invisible_clip; // NaN fails too
                t.mode = if (known) @intFromFloat(v) else mode_fill;
            },
            .Td, .TD => if (o.len == 2) {
                const tx: f32 = @floatCast(o[0].number() orelse 0);
                const ty: f32 = @floatCast(o[1].number() orelse 0);
                if (operator == .TD) t.leading = -ty;
                m.tlm = (Matrix{ .e = tx, .f = ty }).then(m.tlm);
                m.tm = m.tlm;
            },
            .Tm => if (Matrix.of(o)) |given| {
                m.tlm = given;
                m.tm = given;
            },
            .@"T*" => m.next_line(t.*),
        }
        assert(t.mode <= mode_invisible_clip);
    }

    /// Applies text-showing operator `operator` with its operands `o`, calling
    /// `sink.glyph` for each glyph it places; one with the wrong operands shows nothing.
    pub fn show_op(
        m: *Machine,
        t: *State,
        operator: Showing,
        o: []const Object,
        sink: anytype,
    ) !void {
        assert(o.len <= content.operands_max);
        assert(t.mode <= mode_invisible_clip);
        switch (operator) {
            .Tj => if (o.len == 1) try m.show(t.*, o[0], sink),
            .@"'" => if (o.len == 1) {
                m.next_line(t.*);
                try m.show(t.*, o[0], sink);
            },
            .@"\"" => if (o.len == 3) {
                t.word_spacing = @floatCast(o[0].number() orelse 0);
                t.char_spacing = @floatCast(o[1].number() orelse 0);
                m.next_line(t.*);
                try m.show(t.*, o[2], sink);
            },
            .TJ => if (o.len == 1 and o[0] == .array) {
                for (o[0].array) |item| {
                    if (item.number()) |adjust| {
                        const tx: f32 = @floatCast(-adjust / thousandths * t.size * t.scale);
                        m.tm = (Matrix{ .e = tx }).then(m.tm);
                    } else try m.show(t.*, item, sink);
                }
            },
        }
    }

    fn next_line(m: *Machine, t: State) void {
        m.tlm = (Matrix{ .f = -t.leading }).then(m.tlm);
        m.tm = m.tlm;
    }

    /// A string's glyphs placed in turn, the text matrix moved past each.
    fn show(m: *Machine, t: State, s: Object, sink: anytype) !void {
        if (s != .string) return;
        const font = t.font orelse return; // Text with no font set draws nothing
        assert(t.mode <= mode_invisible_clip);
        var glyphs = font.glyphs(s.string);
        const size: Matrix = .{ .a = t.size * t.scale, .d = t.size, .f = t.rise };
        for (0..s.string.len) |_| {
            const g = glyphs.next() orelse break;
            assert(g.chars.len <= text_font.chars_max);
            const advance = (g.width / thousandths * t.size + t.char_spacing +
                if (g.space) t.word_spacing else 0) * t.scale;
            const step: Matrix = .{ .e = advance };
            try sink.glyph(.{
                .glyph = g,
                .at = size.then(m.tm),
                .end = step.then(m.tm),
            });
            m.tm = step.then(m.tm);
        }
    }
};

/// A text state operator's one number (9.3); null for any other operands.
fn one(o: []const Object) ?f64 {
    assert(o.len <= content.operands_max);
    if (o.len != 1) return null;
    return o[0].number();
}
