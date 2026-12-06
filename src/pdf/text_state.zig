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
const Object = object.Object;

/// A 2D affine matrix [a b c d e f] (8.3.4): x' = a x + c y + e, y' = b x + d y + f.
pub const Matrix = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    e: f32 = 0,
    f: f32 = 0,

    /// `m` then `n`: a point through `m` first.
    // Assertions: arithmetic on the file's own numbers, which may be anything finite.
    pub fn then(m: Matrix, n: Matrix) Matrix {
        return .{
            .a = m.a * n.a + m.b * n.c,
            .b = m.a * n.b + m.b * n.d,
            .c = m.c * n.a + m.d * n.c,
            .d = m.c * n.b + m.d * n.d,
            .e = m.e * n.a + m.f * n.c + n.e,
            .f = m.e * n.b + m.f * n.d + n.f,
        };
    }

    pub fn apply(m: Matrix, x: f32, y: f32) [2]f32 {
        return .{ m.a * x + m.c * y + m.e, m.b * x + m.d * y + m.f };
    }

    /// The matrix undoing `m`; null for one that squashes the plane flat.
    // Assertions: arithmetic on the file's own numbers, which may be anything finite.
    pub fn inverted(m: Matrix) ?Matrix {
        const det = m.a * m.d - m.b * m.c;
        if (!(@abs(det) > 0)) return null; // None, or a NaN
        return .{
            .a = m.d / det,
            .b = -m.b / det,
            .c = -m.c / det,
            .d = m.a / det,
            .e = (m.c * m.f - m.d * m.e) / det,
            .f = (m.b * m.e - m.a * m.f) / det,
        };
    }

    /// Six numbers as a matrix; null when they aren't.
    pub fn of(o: []const Object) ?Matrix {
        if (o.len != 6) return null;
        var v: [6]f32 = undefined;
        for (o, &v) |item, *out| out.* = @floatCast(item.number() orelse return null);
        return .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
    }
};

/// What text is drawn with, saved and restored with the graphics state (9.3.1).
pub const State = struct {
    font: ?*const text_font.Font = null,
    size: f32 = 0,
    char_spacing: f32 = 0, // Tc
    word_spacing: f32 = 0, // Tw
    scale: f32 = 1, // Tz, as a share
    leading: f32 = 0, // TL
    rise: f32 = 0, // Ts
    mode: u8 = 0, // Tr: 0 fill, 1 stroke, 2 both, 3 neither, 4 to 7 the same and clip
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

/// The text operators the text object reads (9.3 and 9.4): all but `Tf`, which the
/// caller sets, and `ET`, which ends the object and changes nothing read here.
pub const Operator = enum { BT, Tc, Tw, Tz, TL, Ts, Tr, Td, TD, Tm, @"T*", Tj, @"'", @"\"", TJ };

/// The text object's matrices: the text matrix and the start of its line.
pub const Machine = struct {
    tm: Matrix = .{},
    tlm: Matrix = .{},

    /// Applies text operator `operator` with its operands `o`; one with the wrong
    /// operands changes nothing. A text-showing one calls `sink.glyph` for each glyph.
    pub fn apply(
        m: *Machine,
        t: *State,
        operator: Operator,
        o: []const Object,
        sink: anytype,
    ) !void {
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
                t.scale = @floatCast(v / 100);
            },
            .TL => if (one(o)) |v| {
                t.leading = @floatCast(v);
            },
            .Ts => if (one(o)) |v| {
                t.rise = @floatCast(v);
            },
            .Tr => if (one(o)) |v| {
                t.mode = if (v >= 0 and v <= 7) @intFromFloat(v) else 0;
            },
            .Td, .TD => if (o.len == 2) {
                const tx: f32 = @floatCast(o[0].number() orelse 0);
                const ty: f32 = @floatCast(o[1].number() orelse 0);
                if (operator == .TD) t.leading = -ty;
                m.tlm = (Matrix{ .e = tx, .f = ty }).then(m.tlm);
                m.tm = m.tlm;
            },
            .Tm => if (Matrix.of(o)) |matrix| {
                m.tlm = matrix;
                m.tm = matrix;
            },
            .@"T*" => m.next_line(t.*),
            .Tj, .@"'", .@"\"", .TJ => try m.show_op(t, operator, o, sink),
        }
        assert(t.mode <= 7);
    }

    /// The text-showing operators (9.4.3): `Tj`, `'`, `"` and `TJ`.
    fn show_op(
        m: *Machine,
        t: *State,
        operator: Operator,
        o: []const Object,
        sink: anytype,
    ) !void {
        assert(o.len <= content.operands_max);
        assert(t.mode <= 7);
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
                        const tx: f32 = @floatCast(-adjust / 1000 * t.size * t.scale);
                        m.tm = (Matrix{ .e = tx }).then(m.tm);
                    } else try m.show(t.*, item, sink);
                }
            },
            .BT, .Tc, .Tw, .Tz, .TL, .Ts, .Tr, .Td, .TD, .Tm, .@"T*" => unreachable, // `apply`'s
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
        assert(t.mode <= 7);
        var glyphs = font.glyphs(s.string);
        const size: Matrix = .{ .a = t.size * t.scale, .d = t.size, .f = t.rise };
        for (0..s.string.len) |_| {
            const g = glyphs.next() orelse break;
            assert(g.chars.len <= text_font.chars_max);
            const advance = (g.width / 1000 * t.size + t.char_spacing +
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

test "a matrix and its inverse take a point there and back" {
    const m: Matrix = .{ .a = 0, .b = 2, .c = -3, .d = 0, .e = 10, .f = 20 };
    const back = m.inverted().?;
    const there = m.apply(5, 7);
    const again = back.apply(there[0], there[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 5), again[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 7), again[1], 0.001);
    try std.testing.expect((Matrix{ .a = 0, .d = 0 }).inverted() == null);
}
